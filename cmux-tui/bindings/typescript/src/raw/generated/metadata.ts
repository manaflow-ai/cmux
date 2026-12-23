/* This file is generated. Do not edit by hand. */
/* cmux-tui mux protocol 12; the IR SHA-256 is SDK_IR_SHA256 in metadata.ts. */


export const SDK_SCHEMA_VERSION = 2 as const;
export const MUX_PROTOCOL_VERSION = 12 as const;
export const SDK_IR_SHA256 = "d3cc3f36ad4d9e46d90f843cecf8d2eb3295abcdc8e0fbad23019cd9922be388" as const;
export const PROTOCOL = {
  "id_type": "uint64",
  "javascript_id_policy": "All protocol identifiers are uint64 JSON numbers. JavaScript and TypeScript SDKs must decode them losslessly as bigint (or validated decimal strings at their public boundary), and must not expose IEEE-754 number ids. Pairing request ids, revisions, timestamps, frame sequences, and reservation ids follow the same rule.",
  "name": "cmux-tui-mux",
  "version": 12
} as const;
export const PROFILES = {
  "control": {
    "description": "Base authenticated session-control commands available to ordinary SDK clients.",
    "inherits": []
  },
  "frontend": {
    "description": "Rendering, input, presentation, subscribe, and attach commands.",
    "inherits": [
      "control"
    ]
  },
  "local-admin": {
    "description": "Trusted local administration commands.",
    "inherits": [
      "control"
    ],
    "transport": "Unix-classified transport, including direct Unix and the current stdio relay"
  },
  "provider-authority": {
    "description": "Provider-owned workspace mutation commands.",
    "inherits": [
      "control"
    ],
    "requires_authority": true
  }
} as const;
export const COMMAND_METADATA = {
  "ack-tab-notifications": {
    "authority": "control",
    "since": 12,
    "capability": "notification-ack-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "add-screens-to-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "add-tabs-to-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "api-describe": {
    "authority": "control",
    "since": 12,
    "capability": "api-describe-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Answers the cmux.api/1 per-method contract: strict JSON Schema 2020-12 input, open output and stream schemas, reachable $defs, metadata and resource error schemas for one mux command or resource-api-v2 operation. See spec/commands.md."
    ]
  },
  "api-list": {
    "authority": "control",
    "since": 12,
    "capability": "api-list-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Answers the cmux.api/1 list: describe-api's {registry, surfaces} plus envelope \"cmux.api/1\", each mux section's methods [{name, since, capability, authority, stream}] and events [{name, since, capability, streams}], and each resource-api-v2 section's methods [{name, class}], read from this build's sdk-schema.json and resource-operations-v2.json. See spec/commands.md."
    ]
  },
  "api-llms": {
    "authority": "control",
    "since": 12,
    "capability": "api-list-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Answers {envelope: \"cmux.api/1\", format: \"text/markdown\", text}: api-list as Markdown, one line per method (request fields, gate, first constraint), event and operation, for an agent to call from. See spec/commands.md."
    ]
  },
  "apply-layout": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "attach-surface": {
    "authority": "frontend",
    "since": 5,
    "capability": null,
    "fields": {
      "cols": {
        "since": null,
        "capability": "attach-initial-size"
      },
      "expected_generation": {
        "since": null,
        "capability": "attach-identity-v1"
      },
      "expected_terminal_id": {
        "since": null,
        "capability": "attach-identity-v1"
      },
      "hybrid_frame": {
        "since": null,
        "capability": "agent-cli-hybrid-v1"
      },
      "hybrid_stream": {
        "since": null,
        "capability": "agent-cli-hybrid-v1"
      },
      "mode": {
        "since": 7,
        "capability": null
      },
      "output_coalesce_ms": {
        "since": null,
        "capability": "attach-output-coalesce-v1"
      },
      "replay_history_rows": {
        "since": null,
        "capability": "attach-replay-history-rows-v1"
      },
      "replay_history_start": {
        "since": null,
        "capability": "attach-replay-history-window-v1"
      },
      "resume_generation": {
        "since": null,
        "capability": "terminal-resume-v1"
      },
      "resume_max_bytes": {
        "since": null,
        "capability": "terminal-resume-bounded-v1"
      },
      "resume_offset": {
        "since": null,
        "capability": "terminal-resume-v1"
      },
      "rows": {
        "since": null,
        "capability": "attach-initial-size"
      },
      "snapshot": {
        "since": null,
        "capability": "terminal-snapshot-v1"
      },
      "snapshot_images": {
        "since": null,
        "capability": "terminal-snapshot-images-v1"
      },
      "snapshot_local_history": {
        "since": null,
        "capability": "terminal-snapshot-local-history-v1"
      },
      "snapshot_version": {
        "since": null,
        "capability": "terminal-snapshot-v1"
      },
      "viewer_backlog_bytes": {
        "since": null,
        "capability": "terminal-snapshot-v1"
      }
    },
    "stream": {
      "event_names": [
        "agent-cli-frame",
        "agent-cli-lean",
        "browser-state",
        "colors-changed",
        "detached",
        "frame",
        "notification",
        "output",
        "overflow",
        "render-delta",
        "render-state",
        "resized",
        "scroll-changed",
        "vt-state"
      ],
      "kind": "attach",
      "mode_field": "mode",
      "modes": {
        "browser": [
          "browser-state",
          "frame",
          "notification",
          "scroll-changed",
          "overflow",
          "detached"
        ],
        "bytes": [
          "vt-state",
          "agent-cli-frame",
          "agent-cli-lean",
          "output",
          "resized",
          "colors-changed",
          "scroll-changed",
          "notification",
          "overflow",
          "detached"
        ],
        "render": [
          "render-state",
          "render-delta",
          "scroll-changed",
          "overflow",
          "detached"
        ]
      },
      "ordering": "Initial state precedes the command response. Later surface events preserve order. A resized replay replaces the previous byte mirror; overflow ends that surface stream.",
      "terminal_event": "detached"
    },
    "constraints": [
      "replay_history_rows (bytes mode, no snapshot) limits the vt-state replay to the active area and that many of the newest history rows; the vt-state then carries history_rows_omitted.",
      "replay_history_start (with replay_history_rows) makes the vt-state replay hold that many history rows from that row (0: the oldest kept), then the active area, at most 10000 rows; the vt-state then carries history_rows_omitted and, when rows between the window and the active area are left out, history_rows_skipped. A window that reaches the active area, or a terminal with images or an alternate screen, gets the rows from that row down instead.",
      "A byte viewer that declared attach-replay-history-window-v1 in set-client-info and attached with replay_history_rows gets resized replays of a window of the same size above the active area, with history_rows_omitted.",
      "output_coalesce_ms (bytes mode, no snapshot; 0 to 1000, 0 off) applies only when the connection declared attach-output-coalesce-v1 in set-client-info: output events then come at most once per interval (default 16.667 ms), the first bytes after an idle interval at once.",
      "A connection that declared agent-cli-hybrid-v1 in set-client-info gets a bytes attach (no snapshot) of a terminal whose agent report names claude, codex or opencode as colors-changed, then agent-cli-frame events instead of vt-state and output: a keyframe (base null), or with hybrid_stream and hybrid_frame naming a stream the daemon still keeps at the same size, one delta from that frame; then at most one frame per 100 ms while the screen changes. resized becomes a keyframe at the new size. hybrid_stream and hybrid_frame go together; without the capability they are ignored. With agent-cli-hybrid-v2 declared too, each frame goes as an agent-cli-lean event instead (the same frames in the lean form)."
    ]
  },
  "bind-conversation-tab-session": {
    "authority": "control",
    "since": 12,
    "capability": "agent-session-tabs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Compare-and-swap: applies when the tab's current session equals expected_session (null: none). When the tab already has session the result is replayed:true and nothing commits; another current session fails with conversation_tab.session_conflict naming it; a tab without an agent session source is a bad request. An optional harness is written with the session; the same session with another harness changes the harness alone and is no replay; without harness the recorded one stays. See spec/commands.md."
    ]
  },
  "browser-activate": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only."
    ]
  },
  "browser-back": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only; queue acknowledgement is not page-load success."
    ]
  },
  "browser-forward": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only; queue acknowledgement is not page-load success."
    ]
  },
  "browser-frame-presented": {
    "authority": "frontend",
    "since": 10,
    "capability": "browser-pointer-frame-guard-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Acknowledges the exact rendered browser frame for this connection.",
      "Requires browser-pointer-frame-guard-v1."
    ]
  },
  "browser-host-provider": {
    "authority": "local-admin",
    "since": 12,
    "capability": "browser-host-provider-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Only the verified local app connection (client-hello role main plus a proof) gets a result; every other caller gets error_code origin.forbidden.",
      "The secret is never journaled, logged or put in an event."
    ]
  },
  "browser-insert-text": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only.",
      "The bounded disposable input queue drops newest input when full."
    ]
  },
  "browser-key": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only.",
      "The bounded disposable input queue drops newest input when full."
    ]
  },
  "browser-key-press": {
    "authority": "frontend",
    "since": 10,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only.",
      "One request preserves the atomic press sequence through the bounded input queue."
    ]
  },
  "browser-mouse": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only; coordinates are CSS pixels.",
      "The bounded disposable input queue drops newest input when full."
    ]
  },
  "browser-mouse-guarded": {
    "authority": "frontend",
    "since": 10,
    "capability": "browser-pointer-frame-guard-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only; coordinates are CSS pixels.",
      "The frame sequence must be the exact presented token for this connection.",
      "Requires browser-pointer-frame-guard-v1."
    ]
  },
  "browser-navigate": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Queue acknowledgement only; observe browser-state for outcome.",
      "Navigation is latest-wins."
    ]
  },
  "browser-reload": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only; queue acknowledgement is not page-load success."
    ]
  },
  "browser-wheel": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only; values are CSS pixels.",
      "The bounded disposable input queue drops newest input when full."
    ]
  },
  "browser-wheel-guarded": {
    "authority": "frontend",
    "since": 10,
    "capability": "browser-pointer-frame-guard-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Browser surfaces only; values are CSS pixels.",
      "The frame sequence must be the exact presented token for this connection.",
      "Requires browser-pointer-frame-guard-v1."
    ]
  },
  "cancel-creating-input": {
    "authority": "control",
    "since": 12,
    "capability": "creating-input-cancel-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "terminal_id is the host terminal id (32 hex digits) the caller named in a split, new-pane, new-pane-right or new-tab that is still being created.",
      "Only the connection that sent the creation cancels its input: cancelled is true when the caller owns a creation of the id whose queue was not written or given back yet (also when it cancelled it before), else false and nothing changes.",
      "The creation is not stopped. The caller's queued bytes are dropped with no terminal-input-unclaimed event; bytes other connections queued go back to them with reason cancelled. Input by terminal_id then fails with error code input.cancelled until the creation ends, and for 10 s after a creation that committed."
    ]
  },
  "chief-inspect": {
    "authority": "local-admin",
    "since": 12,
    "capability": "chief-inspect-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The owner's trusted connection only: a registered Unix client with no link peer record acting as the local user (a local client, or the link's owner_session splice). Link-stamped, relayed, WebSocket, unregistered and agent-bound connections are refused with origin.forbidden before anything is forwarded; the remote relay never admits it. Reads: one of nine /api read paths, GET; the owner's memory changes (/api/memory/edit, /api/memory/delete, /api/memory/undo): POST, which the brain refuses to the Chief's own sessions; the reserved query key chief names a non-default Chief's brain. Forwarded as one line to the brain host's tools socket (CMUX_TUI_CHIEF_TOOLS_SOCKET); answers above 5 MiB are refused. Every daemon advertises chief-inspect-v1; one without that socket answers the owner chief.not_configured. See spec/commands.md."
    ]
  },
  "chief-work": {
    "authority": "frontend",
    "since": 12,
    "capability": "chief-work-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Read-only inventory on the configured Chief machine. Only the local owner and the same authenticated owner Channels page admitted by chief-profile-ws-v1 may read it; paired devices, other pages, remote, peer and bound-agent connections are refused with origin.forbidden.",
      "chief names an existing Chief record; the server resolves its configured brain home and acpmux ownership tags. Peer sessions and other Chiefs are excluded. Tasks cover the harness process registry only (taskSources: [harness]); daemon-owned bg tasks keep their separate person-proof gate.",
      "One on-demand snapshot, no subscription or polling. Reads share a 15-second deadline, at most 200 owned sessions and 500 commands; truncated reports bounds. Failed or malformed reads reject with chief.work_unavailable instead of returning empty or partial success. A machine without this Chief home returns chief.work_not_configured; an unknown Chief returns chief.work_not_found. See spec/commands.md."
    ]
  },
  "clear-history": {
    "authority": "control",
    "since": 9,
    "capability": "clear-history-v1",
    "fields": {
      "fallback_key": {
        "since": 9,
        "capability": "clear-history-key-v1"
      }
    },
    "stream": null,
    "constraints": [
      "PTY surfaces only.",
      "Failed responses classify error_delivery as known-not-delivered or ambiguous."
    ]
  },
  "clear-window-title": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "client-focus": {
    "authority": "control",
    "since": 12,
    "capability": "client-focus-v1",
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "close-pane": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "close_sizing": {
        "since": null,
        "capability": "close-sizing-policy-v1"
      },
      "end_terminals": {
        "since": 12,
        "capability": "batch-close-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "close-provider-managed-workspace": {
    "authority": "provider-authority",
    "since": 9,
    "capability": "provider-managed-workspace-authority-v2",
    "fields": {},
    "stream": null,
    "constraints": [
      "Call only after the external provider durably accepts the close."
    ]
  },
  "close-screen": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "end_terminals": {
        "since": 12,
        "capability": "batch-close-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "close-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "close-surface": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "close_sizing": {
        "since": null,
        "capability": "close-sizing-policy-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "close-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {
      "close_sizing": {
        "since": null,
        "capability": "close-sizing-policy-v1"
      },
      "end_terminals": {
        "since": 12,
        "capability": "batch-close-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "close-tabs": {
    "authority": "control",
    "since": 12,
    "capability": "batch-close-v1",
    "fields": {
      "close_sizing": {
        "since": null,
        "capability": "close-sizing-policy-v1"
      },
      "reason": {
        "since": null,
        "capability": "close-reason-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "close-terminal": {
    "authority": "control",
    "since": 9,
    "capability": null,
    "fields": {
      "tab": {
        "since": 12,
        "capability": "terminal-by-tab-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "close-workspace": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "end_terminals": {
        "since": 12,
        "capability": "batch-close-v1"
      },
      "expected_generation": {
        "since": 7,
        "capability": null
      },
      "expected_revision": {
        "since": 7,
        "capability": null
      },
      "if_empty": {
        "since": null,
        "capability": "close-workspace-if-empty-v1"
      },
      "key": {
        "since": 7,
        "capability": "workspace-registry-v1"
      },
      "mutation_id": {
        "since": 7,
        "capability": null
      },
      "origin": {
        "since": 7,
        "capability": null
      },
      "reason": {
        "since": null,
        "capability": "close-reason-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Provider-managed workspaces reject this ordinary mutation."
    ]
  },
  "cloud-attachment-link": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-attachments-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The person's own clients with the app's lease. A local download link (GET /attachments/<token>, byte ranges) that reads the cloud owner's signed URL with the lease. See spec/commands.md."
    ]
  },
  "cloud-attachment-read": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-attachments-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The person's own clients with the app's lease. Bytes of a cloud attachment variant through a signed URL the cloud owner mints; the same result as conversation-attachment-read (hash is the part's hash). See spec/commands.md."
    ]
  },
  "cloud-attachment-upload": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-attachments-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The person's own clients with the app's lease (the verified app, an authenticated page), like every lease command. The same steps, fields, rules and refusals as conversation-attachment-upload; begin asks the cloud owner for an upload slot, commit sends the poster or preview then the file to the cloud owner and answers its record. Rejects: attachment_rejected, cloud_* errors. See spec/commands.md."
    ]
  },
  "cloud-conversation-history": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. limit is 1-200. Calls the cloud. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-conversation-live": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-chief-live-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "A subscriber of the conversation only (not_subscribed). Asks the Cloud owner for its run.live snapshot on the shared socket (run.live.get); the answer arrives as a cloud-conversation-live event. Answers the subscription's state. See spec/commands.md."
    ]
  },
  "cloud-conversation-op": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. One cloud op tagged by kind, forwarded with the client's idempotency key and origin; unsupported kinds are refused with reason unsupported_op. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-conversation-presence": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversation-presence-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "While some client of the daemon subscribes the conversation (not_subscribed). The person views while any client of the daemon views; a change of that goes out as the owner's ephemeral presence.set {conversation, viewing} frame on the shared socket once it is live, again on a new socket while viewing, and off when the last viewing client closes or unsubscribes; nothing is stored. Answers the subscription's state. See spec/commands.md."
    ]
  },
  "cloud-conversation-run": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversation-runs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections and the person's authenticated page (ws-cloud-conversations-v1). One run of Chief agent and its steps after after_seq; a hidden run answers not_found. See spec/commands.md."
    ]
  },
  "cloud-conversation-runs": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversation-runs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections and the person's authenticated page (ws-cloud-conversations-v1). The Cloud owner's runs of Chief agent in the conversation, newest first, limit 1-100. See spec/commands.md."
    ]
  },
  "cloud-conversation-snapshot": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. tail is 1-50. Calls the cloud. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-conversation-subscribe": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Shares one upstream socket per conversation; at most 64. Replies {conversation, state, reason?, account?} with the shared socket's current state, then emits that state as cloud-subscription-state. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-conversation-thread": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-thread-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Needs cloud-conversations-v1 too. limit is 1-200. Calls the cloud. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-conversation-typing": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversation-typing-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "While some client of the daemon subscribes the conversation (not_subscribed). Sends the owner's ephemeral typing {on, conversation} frame on the shared socket once it is live; the newest state replaces one not yet sent; nothing is stored. Answers the subscription's state. See spec/commands.md."
    ]
  },
  "cloud-conversation-unsubscribe": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Ends this connection's interest; the socket closes 60 s after the last subscriber. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-environment": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-environments-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The verified native app only; platform_origin comes from its existing platform resolver and access_token is its cmux install JWT. Neither is a page parameter or the Home lease. action list/get/update/derive maps to GET /v1/cloud-environments, GET or PATCH /v1/cloud-environments/{id}, or POST /v1/environments/derive. Params are the documented per-action object; no arbitrary path or headers. Secrets are write-only and never returned; diagnostics must redact access_token and params. See spec/commands.md."
    ]
  },
  "cloud-host-replica-clear": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-host-replica-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The verified cmux app connection only. Drops the lease; with purge the cloud copy is deleted first (the host's off switch). See spec/commands.md."
    ]
  },
  "cloud-host-replica-set": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-host-replica-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The verified cmux app connection only. Leases the app's install token to the host replica publisher, which enrolls the host and publishes host:<host>/session; never echoes the token. See plans/cmux-next/object-sync/DESIGN.md and spec/commands.md."
    ]
  },
  "cloud-host-replica-status": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-host-replica-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The verified cmux app connection only. Returns state off, connecting, online, unauthenticated, forbidden, purging, backoff or replaced, and the host and seq; never the token. See spec/commands.md."
    ]
  },
  "cloud-inbox-list": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. limit is 1-200. One page from cursor (the next_cursor of the page before), with the owner's next_cursor (null on the last page). Calls the cloud; errors carry error_code, reason and retryable. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-inbox-op": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-inbox-state-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only, the person's clients (the verified app or an authenticated page). op is inbox.pin or inbox.mark_unread, forwarded to the person's UserDO inbox with the client's idempotency key; other kinds are refused with reason unsupported_op. See spec/commands.md."
    ]
  },
  "cloud-inbox-subscribe": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Shares one upstream inbox socket among local clients. Replies {state, reason?, account?} with the shared socket's current state, then emits that state as cloud-subscription-state. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-inbox-unsubscribe": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Ends this connection's inbox interest. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-mux-ack": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. mux.ack for the lease's own chief (agent from the token; an agent field is refused): the wakes of conversation up to seq are handled. Idempotency key mux-ack:<conversation>:<seq>, so a repeated ack is a replay. Replies with the owner's mutation result."
    ]
  },
  "cloud-mux-subscribe": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Subscribes this connection to the leased chief's MuxDO wake queue (mux:<agent>); the agent is the lease token's agt claim, never a request field (no fields are accepted). Refused with mux_needs_chief for a person's session. Replies like cloud-inbox-subscribe, then emits cloud-subscription-state (scope mux). See spec/commands.md."
    ]
  },
  "cloud-mux-unsubscribe": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Releases this connection's interest in the leased chief's wake queue."
    ]
  },
  "cloud-participant-avatar-get": {
    "authority": "local-admin",
    "since": 12,
    "capability": "participant-avatars-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only (and the person's authenticated page). Needs cloud-conversations-v1 too. Calls the cloud. See spec/commands.md."
    ]
  },
  "cloud-requests-list": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Reads the lease person's open message requests (POST /v1/read home.requests.list); no fields are accepted. Returns {requests} with rows whose conversation is not a conversation id dropped. Calls the cloud; errors carry error_code, reason and retryable. See spec/commands.md."
    ]
  },
  "cloud-selfhost-info": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-selfhost-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Needs a self-hosted lease (cloud-session-set with auth \"tailscale\"), else cloud_conversation_rejected with reason not_selfhost. Reads GET /v1/selfhost/info without an Authorization header and returns {kind:\"selfhost\", user_id, login?, display_name?, server_name?}; user_id becomes the lease's account (events carry it as account, cloud-session-status as participant). Calls the cloud; errors carry error_code, reason and retryable. See spec/commands.md."
    ]
  },
  "cloud-session-clear": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Drops the lease. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "cloud-session-set": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Leases the app's cmux Cloud session to the daemon (memory only; never echoed). api_base_url is an https origin (http only for loopback); access_token and expires_at are required. With auth \"tailscale\" (capability cloud-selfhost-v1) the lease names a self-hosted chat server: an http or https origin on a tailnet host (*.ts.net, 100.64.0.0/10, fd7a:115c:a1e0::/48), no access_token, no expiry, and no Authorization header is sent. See plans/cmux-next/home-cloud-proxy.md, plans/cmux-next/dm-group-chat-DESIGN.md and spec/commands.md."
    ]
  },
  "cloud-session-status": {
    "authority": "local-admin",
    "since": 12,
    "capability": "cloud-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections, and with ws-cloud-conversations-v1 paired WebSocket connections. Returns state signed_out, active or expired, and participant for the person's own clients; never the token. See plans/cmux-next/home-cloud-proxy.md and spec/commands.md."
    ]
  },
  "computer-use-approvals": {
    "authority": "local-admin",
    "since": 12,
    "capability": "computer-use-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux Computer Use (docs/computer-use): the Computer Use worker (Linux and Windows: supervised by this daemon; macOS: the cmux Remote host).",
      "action: list, forget, always, never, revoke_sessions, or answer (id, answer: allow_once, allow_session, always, deny, never).",
      "Lowering trust (forget, never, revoke_sessions, a deny answer) is open to any local Unix connection; always and allowing answers are the verified app's only. Pending questions are listed only to the verified app."
    ]
  },
  "computer-use-config": {
    "authority": "local-admin",
    "since": 12,
    "capability": "computer-use-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux Computer Use (docs/computer-use): the Computer Use worker (Linux and Windows: supervised by this daemon; macOS: the cmux Remote host).",
      "config is a Computer Use PolicyConfig (camelCase: mode, deniedApps, allowOwnMachines, pauseOnTakeover, allowForeground, showCursor, cloudVm).",
      "The verified app connection only (origin.forbidden otherwise); the machine owner's computer-use.json still wins."
    ]
  },
  "computer-use-endpoint": {
    "authority": "local-admin",
    "since": 12,
    "capability": "computer-use-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux Computer Use (docs/computer-use): the Computer Use worker (Linux and Windows: supervised by this daemon; macOS: the cmux Remote host).",
      "Answers {state: ready, socket, secret, pid} or {state: starting|off|unavailable, reason}; starts the worker when needed and waits up to 10 s.",
      "Local Unix connections of this user only (never a page, WebSocket or remote peer); the secret is never logged or journaled."
    ]
  },
  "conversation-agent-token": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections bound to the local user only. Mints a new token; the old one stops working. See spec/commands.md."
    ]
  },
  "conversation-attachment-link": {
    "authority": "local-admin",
    "since": 12,
    "capability": "ws-attachments-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local and authenticated WebSocket connections. variant original (default), poster or preview; name follows the attachment name rule. The caller and the hash follow the conversation-attachment-read rule. path is /attachments/<token> on the daemon's WebSocket listener (HTTP GET or HEAD, one byte range), valid for expires_in_ms (10 minutes) or until a restart. Rejects: attachment_rejected (unknown_attachment, no_poster, no_preview, validation_invalid). See spec/commands.md."
    ]
  },
  "conversation-attachment-read": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-attachments-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections, and authenticated WebSocket connections with ws-attachments-v1. variant original (default), poster or preview; length at most 4 MiB. The hash must be referenced by a message of the conversation or uploaded there by the caller. Rejects: attachment_rejected (unknown_attachment, no_poster, no_preview). See spec/commands.md."
    ]
  },
  "conversation-attachment-upload": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-attachments-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections, and authenticated WebSocket connections with ws-attachments-v1; the caller's principal must be a participant of conversation. op begin(conversation, sha256, byte_count, mime_type, name, width?, height?, duration_ms?, poster?|preview?) | chunk(upload, piece, offset, data base64 <= 4 MiB decoded) | commit(upload) | cancel(upload). Cloud attachment allow list and limits (100 MB per file). Rejects: attachment_rejected. See spec/commands.md."
    ]
  },
  "conversation-bind": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Binds the connection to an agent participant for its lifetime. See spec/commands.md."
    ]
  },
  "conversation-create": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. A replay of the same idempotency key and request returns the created conversation with replayed:true. See spec/commands.md."
    ]
  },
  "conversation-draft": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-draft-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only; the connection's bound agent participant publishes. Ephemeral: never stored, only on conversation.events. See spec/commands.md."
    ]
  },
  "conversation-history": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. limit is 1-500. See spec/commands.md."
    ]
  },
  "conversation-import": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local user connections only (an agent-bound connection is refused; the remote relay does not admit it). Appends history from another store once: authors, times and ids are kept, the owner assigns seqs and one rev, skips a message whose author and client_msg_id (or id) it holds, and refuses times that go backward, pass the newest message it holds, or lie in the future. See spec/commands.md."
    ]
  },
  "conversation-inbox-op": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-inbox-state-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. op is {kind:\"inbox.pin\", pinned, position?} or {kind:\"inbox.mark_unread\", unread}; it sets the caller's own list state of a conversation it takes part in (not_participant, unknown_conversation), never a conversation op (no rev). position is at most 2^53-2. See spec/commands.md."
    ]
  },
  "conversation-link-resolve": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-tree-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. url is <scheme>://conversation/<conv_id>[/message/<msg_id>] (scheme cmux or cmux-<tag>, at most 512 bytes; query and fragment ignored), else bad request. An unknown conversation is unknown_conversation, a message unknown or of another conversation unknown_message. path runs from the thread root to the message along reply_to parents. See spec/commands.md."
    ]
  },
  "conversation-list": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. See spec/commands.md."
    ]
  },
  "conversation-live": {
    "authority": "local-admin",
    "since": 12,
    "capability": "chief-live-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. The run.live snapshot: the running runs' streamed text so far (each step at most its last 64 KiB) and activity. See spec/commands.md."
    ]
  },
  "conversation-live-publish": {
    "authority": "local-admin",
    "since": 12,
    "capability": "chief-live-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only; the caller's principal must be an agent participant (not_agent), the run its own (not_run_author) and running (run_not_running). frame is {type:\"step.delta\", conversation, run, step, kind:\"talk\"|\"thought\", seq, text, final?} (text 1-4096 characters, seq from 0 without gaps: seq_gap, step_final) or {type:\"run.activity\", conversation, run, line, since, at} (line 1-80 characters). Never stored. See spec/commands.md."
    ]
  },
  "conversation-op": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Rejects use error_code conversation_rejected with the reason as the error text. See spec/commands.md."
    ]
  },
  "conversation-run": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-runs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. The steps written after after_rev (default 0), oldest write first, limit 1-500 (default 500). An unknown run is run_rejected unknown_run. See spec/commands.md."
    ]
  },
  "conversation-run-append": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-runs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only; the caller's principal must be an agent participant (not_agent) and the run its own (not_run_author). run is {id, turn?, answers?, thread_root?, status?, title?, started_at?, usage?, cost_usd?, model?, harness?, error?, session?, workspace?}; steps (at most 64, 1 MiB) are replaced by id; a run keeps every step (no count cap). Refusals are run_rejected or conversation_rejected. See spec/commands.md."
    ]
  },
  "conversation-runs": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-runs-v1",
    "fields": {
      "answers": {
        "since": null,
        "capability": "conversation-run-answers-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Trusted local connections only. turns (at most 200 reply keys) selects runs by their reply; answers (at most 200 message keys), when conversation-run-answers-v1 is advertised, selects runs answering those messages; otherwise the newest runs started before before_started_at, limit 1-200 (default 50). See spec/commands.md."
    ]
  },
  "conversation-scheduled-list": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-scheduled-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only, never the remote relay. The caller's own Send Later messages (waiting or failed), earliest first; of one conversation when conversation is set. See spec/commands.md."
    ]
  },
  "conversation-scheduled-op": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-scheduled-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only, never the remote relay. op is {kind:\"scheduled.create\", conversation, send_at_ms, send} (send is a message.send op), {kind:\"scheduled.update\", id, send_at_ms?, parts?}, {kind:\"scheduled.cancel\", id} or {kind:\"scheduled.send_now\", id}, on the caller's own messages only. Rejects use error_code schedule_rejected (unknown_scheduled, too_late, too_many, not_a_send) or conversation_rejected. See spec/commands.md."
    ]
  },
  "conversation-search": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-search-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. query is trimmed, 1-200 characters, no control characters; limit is 1-100 (rejects: conversation_rejected with reason invalid_query or invalid_limit). See spec/commands.md."
    ]
  },
  "conversation-snapshot": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. tail is 1-500. See spec/commands.md."
    ]
  },
  "conversation-thread": {
    "authority": "local-admin",
    "since": 12,
    "capability": "conversation-thread-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. limit is 1-500 (default 50). A root that is unknown, in another conversation or a thread reply is unknown_message. See spec/commands.md."
    ]
  },
  "conversation-typing": {
    "authority": "local-admin",
    "since": 12,
    "capability": "local-conversations-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Ephemeral: never stored. See spec/commands.md."
    ]
  },
  "copy": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only."
    ]
  },
  "create-bookmark": {
    "authority": "control",
    "since": 12,
    "capability": "bookmarks-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "create-browser-profile": {
    "authority": "control",
    "since": 12,
    "capability": "browser-profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "create-personal-group": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "create-profile": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "create-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "create-surface-with-receipt": {
    "authority": "control",
    "since": 10,
    "capability": "creation-receipts-v1",
    "fields": {
      "idempotency_key": {
        "since": null,
        "capability": "creation-attempt-keys-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Repeating one origin and receipt with identical fields returns the original creation result.",
      "A new idempotency_key is valid only when durable creation resolution instructs retry_new_idempotency_key."
    ]
  },
  "create-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "create-terminal": {
    "authority": "control",
    "since": 7,
    "capability": "workspace-registry-v1",
    "fields": {
      "create_workspace": {
        "since": 12,
        "capability": "create-terminal-workspace-v1"
      },
      "detached": {
        "since": 12,
        "capability": "detached-terminals-v1"
      },
      "env": {
        "since": 12,
        "capability": "terminal-env-v1"
      },
      "keep": {
        "since": 12,
        "capability": "terminal-reap-v1"
      },
      "shell_args": {
        "since": 12,
        "capability": "terminal-shell-args-v1"
      },
      "terminal_id": {
        "since": 9,
        "capability": null
      },
      "workspace_name": {
        "since": 12,
        "capability": "create-terminal-workspace-v1"
      }
    },
    "stream": null,
    "constraints": [
      "keep:true marks the new terminal kept, so the owner does not end it when it has no tab placement (terminal-reap-v1).",
      "detached:true (detached-terminals-v1) creates a kept terminal with no workspace, pane, screen, or tab; the result has null surface, pane, screen, and workspace, key \"detached\", and terminal_resource_id."
    ]
  },
  "create-workspace": {
    "authority": "control",
    "since": 7,
    "capability": "workspace-registry-v1",
    "fields": {
      "first_tab": {
        "since": null,
        "capability": "workspace-first-tab-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "create-workspace-group": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "delete-bookmark": {
    "authority": "control",
    "since": 12,
    "capability": "bookmarks-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "delete-browser-profile": {
    "authority": "control",
    "since": 12,
    "capability": "browser-profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "delete-personal-group": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "delete-profile": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "delete-saved-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "delete-saved-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "saved-tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "delete-terminal-commands": {
    "authority": "local-admin",
    "since": 12,
    "capability": "terminal-command-history-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Runs after every command queued before it; deleted rows are zeroed (secure delete) and ids are never reused."
    ]
  },
  "delete-workspace-group": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "describe-api": {
    "authority": "control",
    "since": 12,
    "capability": "api-describe-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Answers {registry, surfaces: [{id, protocol, version, min_version, capabilities, digest, counts}]} for the api-registry surfaces this daemon serves (mux and resource-api-v2); digest and counts are cmux-tui/spec/api-registry.json's. See spec/commands.md."
    ]
  },
  "detach-attached-view": {
    "authority": "frontend",
    "since": 10,
    "capability": "view-attachment-detach-v1",
    "fields": {
      "view": {
        "since": 12,
        "capability": "shared-sizing-v1"
      }
    },
    "stream": null,
    "constraints": [
      "The command closes only the named view stream and releases its size contribution.",
      "A retired lease returns outcome:superseded."
    ]
  },
  "detach-client": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {
      "by": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "surface": {
        "since": 12,
        "capability": "shared-sizing-v1"
      }
    },
    "stream": null,
    "constraints": [
      "A participant that is the own view of a client with sizing-view-detach-v1 detaches that view only; the client stays connected."
    ]
  },
  "device-setup": {
    "authority": "local-admin",
    "since": 12,
    "capability": "device-setup-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux device setup|start for the verified app connection only (origin.forbidden otherwise); runs off the connection's dispatcher.",
      "Each step comes first as a device-setup-step control event on the asking connection; the reply (the summary line) ends the request, so no stream stays open.",
      "Never quits or replaces a running app and never turns sharing on; the agents permission only with allow_agents."
    ]
  },
  "export-layout": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "feed-local-handoff-abort": {
    "authority": "local-admin",
    "since": 12,
    "capability": "feed-local-owner-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Needs the verified cmux app connection (the frontend actor); any other connection is refused with forbidden.",
      "Send only after feed.adopt.cancel answered cancelled: true. Idempotent on an open item; a moved item refuses with feed.invalid_state.",
      "See spec/commands.md for the result object."
    ]
  },
  "feed-local-handoff-begin": {
    "authority": "local-admin",
    "since": 12,
    "capability": "feed-local-owner-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Needs the verified cmux app connection (the frontend actor); any other connection is refused with forbidden.",
      "Idempotent on a handing-off item; a moved item refuses with feed.invalid_state.",
      "See spec/commands.md for the result object."
    ]
  },
  "feed-local-handoff-done": {
    "authority": "local-admin",
    "since": 12,
    "capability": "feed-local-owner-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Needs the verified cmux app connection (the frontend actor); any other connection is refused with forbidden.",
      "Idempotent with the same home; an open item refuses with feed.invalid_state.",
      "See spec/commands.md for the result object."
    ]
  },
  "feed-local-list": {
    "authority": "control",
    "since": 12,
    "capability": "feed-local-owner-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "state is open, handing_off or moved; the app rebuilds its handoff queue from handing_off items.",
      "See spec/commands.md for the result object."
    ]
  },
  "feed-local-read": {
    "authority": "control",
    "since": 12,
    "capability": "feed-local-owner-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "All or nothing: a moved item refuses with owner.unreachable and a handing-off item with feed.moving (both retryable).",
      "See spec/commands.md for the result object."
    ]
  },
  "float-pane": {
    "authority": "control",
    "since": 12,
    "capability": "floating-panes-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "mode is \"toggle\", \"on\" or \"off\" (default \"toggle\"). x, y, w and h are the frame as fractions of the screen's pane area: all four or none.",
      "A screen keeps at least one tiled pane. A pane of a stack, of a docked column or of a column with rows does not float.",
      "Requests of one client with one transaction are one layout-undo entry. See spec/commands.md for the result object and error codes."
    ]
  },
  "flush-launch-snapshot": {
    "authority": "control",
    "since": 12,
    "capability": "launch-snapshot-flush-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Writes the launch snapshot (launch-snapshot-v1) now, with no settle, max delay or byte-budget wait, and answers once it landed or after 1 s: flushed is true when the file holds the session's state as of the request (written now, or already the same), false when the session has no launch snapshot writer, the write failed or the wait passed (the write still happens).",
      "The daemon writes the same way on its own when a connection that wrote a native frontend projection closes (a quit, force quit, crash or kill of the app); a client sends this when it wants the answer. Other changes keep the settled timing."
    ]
  },
  "focus-direction": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "focus-pane": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "forget-session": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "get-blob": {
    "authority": "control",
    "since": 12,
    "capability": "icon-assets-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "get-browser-provider": {
    "authority": "local-admin",
    "since": 10,
    "capability": "browser-provider-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Provider endpoints and targets are disclosed only over a trusted local transport; bearer credentials are accepted only during registration and are never returned.",
      "Automation must select a target by stable tab id instead of treating CDP discovery as topology authority."
    ]
  },
  "get-cell-pixels": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "get-frontend-browser-history": {
    "authority": "control",
    "since": 12,
    "capability": "frontend-browser-history-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "get-frontend-projection": {
    "authority": "control",
    "since": 7,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Each identifier is nonempty, contains no control character, and is at most 128 bytes."
    ]
  },
  "get-host-size-policy": {
    "authority": "control",
    "since": 12,
    "capability": "host-size-policy-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The host policy applies to every terminal without a terminal override or workspace default."
    ]
  },
  "get-size-state": {
    "authority": "control",
    "since": 12,
    "capability": "shared-sizing-v1",
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "history-search": {
    "authority": "local-admin",
    "since": 12,
    "capability": "history-search-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only; advertised while the daemon has a search index. query is trimmed, 1-200 characters, no control characters; kinds are chat, command, scrollback, tab or workspace; limit is 1-100 (default 20). See spec/commands.md."
    ]
  },
  "home-inbox": {
    "authority": "local-admin",
    "since": 12,
    "capability": "home-inbox-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. See spec/commands.md."
    ]
  },
  "identify": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "machine_metadata": {
        "since": 12,
        "capability": "machine-identity-v1"
      },
      "restore_progress": {
        "since": 12,
        "capability": null
      },
      "revisions": {
        "since": 12,
        "capability": null
      }
    },
    "stream": null,
    "constraints": []
  },
  "ids": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Short ids are snapshot-local labels; command parameters accept numeric ids only."
    ]
  },
  "import-bookmarks": {
    "authority": "control",
    "since": 12,
    "capability": "bookmarks-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "import-session-organization": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "journal-frontend-event": {
    "authority": "control",
    "since": 10,
    "capability": "frontend-journal-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The server derives producer identity from the authenticated control client."
    ]
  },
  "list-agents": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "list-bookmarks": {
    "authority": "control",
    "since": 12,
    "capability": "bookmarks-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "list-clients": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "list-notifications": {
    "authority": "control",
    "since": 12,
    "capability": "notification-ack-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "list-personal": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {
      "known": {
        "since": 12,
        "capability": "list-personal-known-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "list-saved-screen-groups": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "list-saved-tab-groups": {
    "authority": "control",
    "since": 12,
    "capability": "saved-tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "list-tab-groups": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "list-terminal-commands": {
    "authority": "local-admin",
    "since": 12,
    "capability": "terminal-command-history-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Returns the newest limit unexpired rows with an id above after_id, oldest first; truncated is true when older rows after after_id were left out.",
      "deletions counts client deletes (not expiry); a reader that saw another deletions or registry_id reads again from the start and drops rows older than retention_days itself."
    ]
  },
  "list-terminals": {
    "authority": "control",
    "since": 9,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "list-workspace-groups": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "list-workspaces": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "after": {
        "since": 12,
        "capability": "list-workspaces-page-v1"
      },
      "have": {
        "since": 12,
        "capability": "list-workspaces-have-v1"
      },
      "known": {
        "since": 12,
        "capability": "list-workspaces-known-v1"
      },
      "limit": {
        "since": 12,
        "capability": "list-workspaces-limit-v1"
      },
      "since": {
        "since": null,
        "capability": "workspace-list-delta-v1"
      },
      "snapshot": {
        "since": null,
        "capability": "list-workspaces-snapshot-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "live-auto": {
    "authority": "local-admin",
    "since": 12,
    "capability": "live-auto-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only; never journaled.",
      "op is start, stop or status; start needs worktree. Each routed save is a swap.done event on subscribe. See spec/commands.md."
    ]
  },
  "machine-listening-tcp": {
    "authority": "control",
    "since": 12,
    "capability": "machine-listening-tcp-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Routine Cloud port inventory uses this command over the authenticated private cmux-tui link."
    ]
  },
  "machine-usage": {
    "authority": "control",
    "since": 12,
    "capability": "machine-usage-v1",
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "mark-workspaces-provider-managed": {
    "authority": "provider-authority",
    "since": 9,
    "capability": "provider-managed-workspace-authority-v2",
    "fields": {},
    "stream": null,
    "constraints": [
      "Authority must match the value provisioned before this mux generation accepted control clients."
    ]
  },
  "mint-terminal-renderer": {
    "authority": "frontend",
    "since": 9,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Only terminal-host-backed PTYs can mint one-use renderer credentials."
    ]
  },
  "mint-terminal-renderer-by-terminal": {
    "authority": "frontend",
    "since": 11,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "The terminal resource ID is resolved atomically to the live terminal-host-backed PTY before minting a one-use renderer credential."
    ]
  },
  "move-bookmark": {
    "authority": "control",
    "since": 12,
    "capability": "bookmarks-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-browser-profile": {
    "authority": "control",
    "since": 12,
    "capability": "browser-profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-column": {
    "authority": "control",
    "since": 12,
    "capability": "column-move-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "pane names any pane of the column that moves; the whole column (every pane, split and row) trades places with its neighbor in direction.",
      "A docked column never moves and is never crossed. See spec/commands.md for the result object and error codes."
    ]
  },
  "move-personal-group": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-profile": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-screen": {
    "authority": "control",
    "since": 12,
    "capability": "screen-metadata-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "transaction": {
        "since": 12,
        "capability": "tab-drag-v1"
      }
    },
    "stream": null,
    "constraints": [
      "An out-of-range index clamps to the destination end."
    ]
  },
  "move-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab-group-to-column": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab-group-to-new-workspace": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab-group-to-split": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {
      "sizing": {
        "since": null,
        "capability": "split-sizing-policy-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab-to-column": {
    "authority": "control",
    "since": 12,
    "capability": "tab-drag-v1",
    "fields": {
      "dock": {
        "since": 12,
        "capability": "dock-columns-v1"
      },
      "keep_focus": {
        "since": 12,
        "capability": "tab-split-keep-focus-v1"
      },
      "pane_id": {
        "since": 12,
        "capability": "tab-column-client-pane-v1"
      },
      "respawn": {
        "since": 12,
        "capability": "tab-column-respawn-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab-to-new-workspace": {
    "authority": "control",
    "since": 12,
    "capability": "tab-drag-v1",
    "fields": {
      "name": {
        "since": null,
        "capability": "tab-workspace-name-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab-to-split": {
    "authority": "control",
    "since": 12,
    "capability": "tab-drag-v1",
    "fields": {
      "keep_focus": {
        "since": 12,
        "capability": "tab-split-keep-focus-v1"
      },
      "pane_id": {
        "since": 12,
        "capability": "tab-split-client-pane-v1"
      },
      "respawn": {
        "since": 12,
        "capability": "tab-split-respawn-v1"
      },
      "sizing": {
        "since": null,
        "capability": "split-sizing-policy-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-tab-to-workspace": {
    "authority": "control",
    "since": 12,
    "capability": "tab-workspace-move-v1",
    "fields": {
      "transaction": {
        "since": 12,
        "capability": "tab-drag-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Moves the existing tab to the selected workspace or atomically creates a workspace when workspace is omitted."
    ]
  },
  "move-terminal": {
    "authority": "control",
    "since": 9,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "A move to the current workspace still commits a terminal revision with changed:false."
    ]
  },
  "move-workspace": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "expected_generation": {
        "since": 7,
        "capability": null
      },
      "expected_revision": {
        "since": 7,
        "capability": null
      },
      "key": {
        "since": 7,
        "capability": "workspace-registry-v1"
      },
      "mutation_id": {
        "since": 7,
        "capability": null
      },
      "origin": {
        "since": 7,
        "capability": null
      }
    },
    "stream": null,
    "constraints": []
  },
  "move-workspace-group": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "move-workspace-to-group": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "new-browser-tab": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Bootstrap and navigation failures are asynchronous browser-state outcomes."
    ]
  },
  "new-conversation-tab": {
    "authority": "control",
    "since": 12,
    "capability": "conversation-tabs-v1",
    "fields": {
      "agent_session": {
        "since": null,
        "capability": "agent-session-tabs-v1"
      },
      "page": {
        "since": null,
        "capability": "page-tabs-v1"
      },
      "place": {
        "since": null,
        "capability": "tab-create-place-v1"
      },
      "route": {
        "since": null,
        "capability": "page-tab-route-v1"
      },
      "split": {
        "since": null,
        "capability": "conversation-tab-split-v1"
      },
      "transaction": {
        "since": null,
        "capability": "conversation-tab-transaction-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Send conversation and owner (owner is local or cloud; conversation is a conv_ id), agent_session (agent-session-tabs-v1: host install:<id>, optional session and harness), or page (page-tabs-v1: 1 to 64 lowercase letters, digits or '-', '_', '.'): exactly one source. pane and workspace are exclusive (workspace: its active pane, or its first pane when empty). origin and mutation_id are sent together; a retry with the same pair returns the first tab with replayed:true, the same pair with another source or target fails with idempotency.conflict, and a retry after that tab closed fails with error_code frontend_browser_key_closed. split (conversation-tab-split-v1) needs pane and excludes workspace. See spec/commands.md."
    ]
  },
  "new-frontend-browser-tab": {
    "authority": "control",
    "since": 12,
    "capability": "frontend-browser-tabs-v1",
    "fields": {
      "place": {
        "since": null,
        "capability": "tab-create-place-v1"
      },
      "split": {
        "since": null,
        "capability": "frontend-browser-tab-split-v1"
      },
      "transaction": {
        "since": null,
        "capability": "tab-create-place-v1"
      },
      "workspace": {
        "since": null,
        "capability": "frontend-browser-tab-workspace-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "new-pane": {
    "authority": "control",
    "since": 9,
    "capability": null,
    "fields": {
      "cwd": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      },
      "env": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      },
      "keep": {
        "since": 12,
        "capability": "terminal-reap-v1"
      },
      "pane_id": {
        "since": 12,
        "capability": "split-client-keys-v1"
      },
      "shell_args": {
        "since": 12,
        "capability": "terminal-shell-args-v1"
      },
      "tab_id": {
        "since": 12,
        "capability": "split-client-keys-v1"
      },
      "terminal_id": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      }
    },
    "stream": null,
    "constraints": [
      "terminal_id names the new terminal's host id so a caller can put it in env before the child starts; a malformed or existing id is rejected and nothing is created (terminal-placement-env-v1).",
      "pane_id and tab_id are the caller-minted public ids of the new pane and its tab; a request that names pane_id (else terminal_id) is keyed by it: a retry of the same request returns the first result with replayed:true, another request with the same key is refused with creation.conflict, and an id that names an existing or deleted resource is refused with pane_id_exists or tab_id_exists before anything is created (split-client-keys-v1)."
    ]
  },
  "new-pane-right": {
    "authority": "control",
    "since": 9,
    "capability": "viewport-splits-v1",
    "fields": {
      "cwd": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      },
      "env": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      },
      "keep": {
        "since": 12,
        "capability": "terminal-reap-v1"
      },
      "kind": {
        "since": 12,
        "capability": "pane-browser-kind-v1"
      },
      "pane_id": {
        "since": 12,
        "capability": "split-client-keys-v1"
      },
      "shell_args": {
        "since": 12,
        "capability": "terminal-shell-args-v1"
      },
      "side": {
        "since": 12,
        "capability": "column-left-v1"
      },
      "tab_id": {
        "since": 12,
        "capability": "split-client-keys-v1"
      },
      "terminal_id": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      },
      "url": {
        "since": 12,
        "capability": "pane-browser-kind-v1"
      }
    },
    "stream": null,
    "constraints": [
      "terminal_id names the new terminal's host id so a caller can put it in env before the child starts; a malformed or existing id is rejected and nothing is created (terminal-placement-env-v1).",
      "kind \"browser\" requires a non-empty url and creates a browser pane at that url; url without kind \"browser\", an unknown kind, and cwd, env, keep, terminal_id or shell_args with kind \"browser\" are rejected and nothing is created (pane-browser-kind-v1).",
      "pane_id and tab_id are the caller-minted public ids of the new pane and its tab; a request that names pane_id (else terminal_id) is keyed by it: a retry of the same request returns the first result with replayed:true, another request with the same key is refused with creation.conflict, and an id that names an existing or deleted resource is refused with pane_id_exists or tab_id_exists before anything is created (split-client-keys-v1)."
    ]
  },
  "new-remote-terminal-tab": {
    "authority": "control",
    "since": 12,
    "capability": "remote-terminal-tabs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "new-row": {
    "authority": "control",
    "since": 12,
    "capability": "rows-v1",
    "fields": {
      "pane_id": {
        "since": null,
        "capability": "row-client-keys-v1"
      },
      "tab_id": {
        "since": null,
        "capability": "row-client-keys-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Opens a new row of height_permille below the row of pane in that pane's column, holding one new pane with one new terminal. On a split screen the screen's tree first becomes the only row of one column.",
      "transaction (1-128 printable ASCII) is echoed in the result and in the screen-changed delta of the commit.",
      "See spec/commands.md for the result object and error codes."
    ]
  },
  "new-screen": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "env": {
        "since": 12,
        "capability": "screen-terminal-env-v1"
      },
      "shell_args": {
        "since": 12,
        "capability": "screen-terminal-env-v1"
      },
      "terminal_id": {
        "since": 12,
        "capability": "screen-terminal-env-v1"
      }
    },
    "stream": null,
    "constraints": [
      "screen_name, color, icon, pinned, index, and group need capability screen-metadata-v1 (group: screen-groups-v1); the result then also carries screen.",
      "env, terminal_id, and shell_args need capability screen-terminal-env-v1: the new screen's terminal takes them as on new-pane, and the result then also carries terminal_id."
    ]
  },
  "new-tab": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "env": {
        "since": 12,
        "capability": "terminal-env-v1"
      },
      "keep": {
        "since": 12,
        "capability": "terminal-reap-v1"
      },
      "place": {
        "since": 12,
        "capability": "tab-create-place-v1"
      },
      "shell_args": {
        "since": 12,
        "capability": "terminal-shell-args-v1"
      },
      "terminal_id": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      },
      "transaction": {
        "since": 12,
        "capability": "tab-create-place-v1"
      }
    },
    "stream": null,
    "constraints": [
      "keep:true marks the new terminal kept, so the owner does not end it when it has no tab placement (terminal-reap-v1).",
      "terminal_id names the new terminal's host id so a caller can put it in env before the child starts; a malformed or existing id is rejected and nothing is created (terminal-placement-env-v1)."
    ]
  },
  "new-workspace": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "note-size-activity": {
    "authority": "control",
    "since": 12,
    "capability": "shared-sizing-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Requires client capability shared-sizing-v1.",
      "Only explicit input or focus is activity, never hover or visibility."
    ]
  },
  "notify": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {
      "source": {
        "since": 12,
        "capability": "notification-source-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "offer-link-to-phone": {
    "authority": "local-admin",
    "since": 12,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Unix connection of this Mac's own app only (never a remote device). HTTP(S) only. Sends one phone-open-link control event to the phone that drives the terminal when its last key into it came from that phone within two minutes, a connection of that phone that declared phone-open-link-v1 is attached to it, and the address is public; otherwise offered is false and nothing happens. No resource or journal mutation; the URL is never logged."
    ]
  },
  "page-credential": {
    "authority": "local-admin",
    "since": 12,
    "capability": "page-credential-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Without page: the verified cmux app connection only. Returns credential and expires_in: a single-use pairing-store credential (2 min, its own bound) for the app's own page. With page: trusted local connections; the credential is bound to that page. See spec/commands.md."
    ]
  },
  "pairing-response": {
    "authority": "local-admin",
    "since": 7,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "The request id must identify a live, unexpired pairing challenge."
    ]
  },
  "pane-neighbor": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "park-tabs": {
    "authority": "control",
    "since": 12,
    "capability": "tab-park-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "paste-image": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-image-paste-v1",
    "fields": {
      "filename": {
        "since": null,
        "capability": "terminal-file-paste-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Requires terminal-image-paste-v1 and a current connection-owned attachment lease for the exact public terminal. Begin(mime,size), chunk(offset,data), commit, cancel. With terminal-file-paste-v1, begin(filename,size) accepts a regular file, including an empty file, instead of an image MIME. Filename is a validated basename, never a path; the daemon chooses the private temporary directory. 48 KiB chunks; committed temporary files expire after 600 seconds."
    ]
  },
  "pin-workspace": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "ping": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "process-census": {
    "authority": "local-admin",
    "since": 12,
    "capability": "process-census-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only; read-only, never journaled.",
      "Hosts are classified from records, leases and session guards, never from process arguments. See spec/commands.md."
    ]
  },
  "process-info": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only."
    ]
  },
  "program-resume-records": {
    "authority": "control",
    "since": 12,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Never carries a terminal's OSC 7577 token.",
      "Records of a closed terminal are not listed."
    ]
  },
  "put-blob": {
    "authority": "control",
    "since": 12,
    "capability": "icon-assets-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "media_type is image/png, image/jpeg, image/webp, or image/svg+xml; data is standard base64.",
      "See spec/commands.md for the limits and the result object."
    ]
  },
  "put-frontend-projection": {
    "authority": "control",
    "since": 7,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "put-session": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "quick-terminal": {
    "authority": "control",
    "since": 12,
    "capability": "quick-terminal-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "mode is \"toggle\", \"show\" or \"hide\" (default \"toggle\"). x, y, w and h are the frame of a quick terminal that the request makes, as fractions of the screen's pane area: all four or none.",
      "A workspace has one quick terminal or none. A hide closes nothing: the pane keeps its terminal and its entry of Screen.floating.",
      "See spec/commands.md for the result object and error codes."
    ]
  },
  "read-screen": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only."
    ]
  },
  "read-scrollback": {
    "authority": "control",
    "since": 7,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only; row indexes are snapshot-relative and not durable."
    ]
  },
  "reattach-view": {
    "authority": "control",
    "since": 12,
    "capability": "sizing-view-detach-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Only a view detached by detach-client can be reattached."
    ]
  },
  "record-notification-delivery": {
    "authority": "control",
    "since": 12,
    "capability": "notification-ack-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "register-browser-provider": {
    "authority": "local-admin",
    "since": 10,
    "capability": "browser-provider-v1",
    "fields": {
      "hosting": {
        "since": null,
        "capability": "browser-provider-native-hosting-v1"
      }
    },
    "stream": null,
    "constraints": [
      "The lease is scoped to the trusted local control connection and is released on disconnect.",
      "The endpoint must be an explicit loopback ws URL with no credentials or fragment.",
      "Bearer authentication is optional and sends the token only in the CDP WebSocket upgrade Authorization header.",
      "Each registration replaces that connection's complete target set; target ids are never journaled.",
      "All provider clients of one live registration must agree on hosting."
    ]
  },
  "release-attached-view-size": {
    "authority": "frontend",
    "since": 10,
    "capability": "view-attachment-lease-v1",
    "fields": {
      "view": {
        "since": 12,
        "capability": "shared-sizing-v1"
      }
    },
    "stream": null,
    "constraints": [
      "The attach stream remains live for cached rendering."
    ]
  },
  "release-surface-size": {
    "authority": "control",
    "since": 7,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "An absent lease is a successful no-op."
    ]
  },
  "release-workspace-names": {
    "authority": "control",
    "since": 12,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Idempotent: a second call releases nothing."
    ]
  },
  "reload-config": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "remote-host-app": {
    "authority": "local-admin",
    "since": 12,
    "capability": "remote-host-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux Remote (docs/cmux-remote.md): the daemon's signed host for Computer Use and Screen Sharing, macOS only; elsewhere the commands answer that it runs on macOS only.",
      "The verified app connection only; the secret admits only that app process and is never logged or journaled."
    ]
  },
  "remote-host-call": {
    "authority": "local-admin",
    "since": 12,
    "capability": "remote-host-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux Remote (docs/cmux-remote.md): the daemon's signed host for Computer Use and Screen Sharing, macOS only; elsewhere the commands answer that it runs on macOS only.",
      "Any local Unix connection may read, refresh, request a grant, restart a worker and lower access; turning sharing on or raising a device's access is the verified app's only (origin.forbidden otherwise)."
    ]
  },
  "remote-host-config": {
    "authority": "local-admin",
    "since": 12,
    "capability": "remote-host-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux Remote (docs/cmux-remote.md): the daemon's signed host for Computer Use and Screen Sharing, macOS only; elsewhere the commands answer that it runs on macOS only.",
      "The verified app connection only; the daemon saves the switches and starts or stops the host.",
      "app_permissions is the app's own Screen Recording and Accessibility: kept in memory only and shown as remote-host-status app.permissions; a call with no switch set never saves, starts or stops anything."
    ]
  },
  "remote-host-status": {
    "authority": "local-admin",
    "since": 12,
    "capability": "remote-host-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "cmux Remote (docs/cmux-remote.md): the daemon's signed host for Computer Use and Screen Sharing, macOS only; elsewhere the commands answer that it runs on macOS only.",
      "Never starts the host. The device list under host.screen.devices is the verified app's only."
    ]
  },
  "remote-terminal-snapshot": {
    "authority": "control",
    "since": 12,
    "capability": "remote-terminal-tabs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "remove-screens-from-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "remove-tabs-from-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "rename-pane": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "An empty name clears the pane name."
    ]
  },
  "rename-provider-managed-workspace": {
    "authority": "provider-authority",
    "since": 9,
    "capability": "provider-managed-workspace-authority-v2",
    "fields": {},
    "stream": null,
    "constraints": [
      "Call only after the external provider durably accepts the rename."
    ]
  },
  "rename-screen": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "An empty name clears the screen name."
    ]
  },
  "rename-surface": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "An empty name clears the surface name."
    ]
  },
  "rename-workspace": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "expected_generation": {
        "since": 7,
        "capability": null
      },
      "expected_name_revision": {
        "since": 12,
        "capability": "workspace-name-source-v1"
      },
      "expected_revision": {
        "since": 7,
        "capability": null
      },
      "key": {
        "since": 7,
        "capability": "workspace-registry-v1"
      },
      "mutation_id": {
        "since": 7,
        "capability": null
      },
      "origin": {
        "since": 7,
        "capability": null
      },
      "release": {
        "since": 12,
        "capability": "workspace-name-source-v1"
      },
      "source": {
        "since": 12,
        "capability": "workspace-name-source-v1"
      }
    },
    "stream": null,
    "constraints": [
      "Provider-managed workspaces reject this ordinary mutation."
    ]
  },
  "reopen-saved-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "reopen-saved-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "saved-tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "report-agent": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "A stored hook report outranks later socket reports until another hook report or surface close."
    ]
  },
  "report-focus": {
    "authority": "control",
    "since": 12,
    "capability": "client-focus-v1",
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "resize-attached-view": {
    "authority": "frontend",
    "since": 10,
    "capability": "view-attachment-lease-v1",
    "fields": {
      "identity": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "view": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "view_cell_height": {
        "since": 12,
        "capability": "terminal-cell-pixels-v1"
      },
      "view_cell_width": {
        "since": 12,
        "capability": "terminal-cell-pixels-v1"
      }
    },
    "stream": null,
    "constraints": [
      "The lease must belong to this connection and surface.",
      "A retired lease returns outcome:superseded without changing replacement views.",
      "With view instead of lease, creates or updates a relay sub-view of this connection."
    ]
  },
  "resize-surface": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "resolve-terminal": {
    "authority": "control",
    "since": 9,
    "capability": null,
    "fields": {
      "tab": {
        "since": 12,
        "capability": "terminal-by-tab-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "restart-tab": {
    "authority": "control",
    "since": 12,
    "capability": "tab-restart-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "run": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {
      "key": {
        "since": 9,
        "capability": null
      }
    },
    "stream": null,
    "constraints": []
  },
  "save-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "save-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "saved-tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "scroll-surface": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only; negative values scroll up."
    ]
  },
  "select-screen": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "select-tab": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "select-workspace": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "send": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "expect_agent": {
        "since": null,
        "capability": "send-expect-agent-v1"
      },
      "expect_foreground": {
        "since": null,
        "capability": "send-expect-foreground-v1"
      },
      "input_id": {
        "since": null,
        "capability": "send-input-id-v1"
      },
      "paste": {
        "since": 7,
        "capability": null
      },
      "submit": {
        "since": null,
        "capability": "send-expect-agent-v1"
      },
      "terminal_id": {
        "since": null,
        "capability": "terminal-input-while-creating-v1"
      }
    },
    "stream": null,
    "constraints": [
      "With terminal_id, input for a terminal still being created is queued in one FIFO per id (at most 65536 bytes; over it the request fails with input.overflow and queues nothing) and written before any later input when the terminal is live; the result is {queued:true}. A failed, cancelled or expired (10 s after the first queued byte) creation writes nothing and gives each sending connection its bytes back in a terminal-input-unclaimed control event. After the creator's cancel-creating-input (creating-input-cancel-v1), terminal_id fails with error code input.cancelled."
    ]
  },
  "send-key": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only."
    ]
  },
  "server-stats": {
    "authority": "local-admin",
    "since": 12,
    "capability": "server-stats-v1",
    "fields": {
      "restore_progress": {
        "since": 12,
        "capability": null
      }
    },
    "stream": null,
    "constraints": [
      "Owner-only diagnostics; never journaled and safe to poll.",
      "include names optional result sections (resource_projection, write_path, locks, hook_queue, disk, commands, journal_followers, and disk_checkpoints, which adds checkpoints to disk); unknown names are ignored."
    ]
  },
  "set-attach-visibility": {
    "authority": "frontend",
    "since": 12,
    "capability": "attach-visibility-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Applies to the caller's snapshot attaches (attach-surface with snapshot ghostsnp) of the surface on this connection; viewers is 0 when there is none.",
      "A hidden viewer gets its output once per wall-clock second (every hidden viewer of the daemon on the same second), at once when its batch passes 256 KiB, before any snapshot, and at once when it is shown again; no byte is dropped."
    ]
  },
  "set-cell-pixels": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Accepted browser resizes complete asynchronously."
    ]
  },
  "set-client-info": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {
      "api_revision": {
        "since": 12,
        "capability": null
      },
      "api_version": {
        "since": 12,
        "capability": null
      },
      "device_id": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "device_kind": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "device_name": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "display_name": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "install": {
        "since": 12,
        "capability": null
      },
      "remote": {
        "since": 12,
        "capability": "host-size-policy-v1"
      },
      "user_id": {
        "since": 12,
        "capability": "shared-sizing-v1"
      },
      "version": {
        "since": 12,
        "capability": null
      }
    },
    "stream": null,
    "constraints": []
  },
  "set-client-sizing": {
    "authority": "control",
    "since": 10,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "set-column-dock": {
    "authority": "control",
    "since": 12,
    "capability": "dock-columns-v1",
    "fields": {
      "pinned": {
        "since": 12,
        "capability": "pinned-dock-v1"
      },
      "role": {
        "since": 12,
        "capability": "dock-column-role-v1"
      }
    },
    "stream": null,
    "constraints": [
      "edge is \"left\" or \"right\" (default \"right\"); mode is \"docked\" or \"overlay\" (default \"docked\"). role is \"agent_chat\" with dock-column-role-v1 (default none).",
      "permanent: true (permanent-dock-v1) marks the column permanent; false or omitted keeps the current value. An undock, edge change or replacement of a permanent column answers error_code \"dock-column-permanent\".",
      "pinned: true (pinned-dock-v1) marks the column pinned (the Home dock); false or omitted keeps the current value, and allow_tabs changes only with column.update. A pinned column keeps its first tab, takes no other tab unless allow_tabs is on, and refuses an undock, edge change or replacement with error_code \"dock-column-pinned\".",
      "See spec/commands.md for the result object."
    ]
  },
  "set-default-colors": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "complete": {
        "since": 9,
        "capability": null
      },
      "cursor": {
        "since": 9,
        "capability": null
      },
      "cursor_blink": {
        "since": 9,
        "capability": null
      },
      "cursor_style": {
        "since": 9,
        "capability": null
      },
      "palette": {
        "since": 9,
        "capability": null
      },
      "selection_bg": {
        "since": 9,
        "capability": null
      },
      "selection_fg": {
        "since": 9,
        "capability": null
      }
    },
    "stream": null,
    "constraints": [
      "Color strings are exactly #rrggbb.",
      "With complete:true, absent optional values reset to built-in defaults."
    ]
  },
  "set-divider-visible": {
    "authority": "control",
    "since": 12,
    "capability": "split-divider-visibility-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The split must not be a viewport column or row boundary; the same value again changes nothing and sends no event."
    ]
  },
  "set-frontend-browser-history": {
    "authority": "control",
    "since": 12,
    "capability": "frontend-browser-history-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-host-size-policy": {
    "authority": "control",
    "since": 12,
    "capability": "host-size-policy-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Writes mobile.terminalSizing and mobile.terminalSizingOrder in the host's settings file, then applies them."
    ]
  },
  "set-layout-sizes": {
    "authority": "control",
    "since": 12,
    "capability": "layout-sizes-batch-v1",
    "fields": {
      "expected_layout_revision": {
        "since": null,
        "capability": "layout-revision-fence-v1"
      }
    },
    "stream": null,
    "constraints": [
      "All values are on one screen; a refused value refuses them all, and nothing changes."
    ]
  },
  "set-personal-terminal": {
    "authority": "control",
    "since": 12,
    "capability": "personal-terminals-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-personal-workspace": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {
      "remote_localhost": {
        "since": 12,
        "capability": "personal-remote-localhost-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-profile-follows": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-ratio": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "set-row-heights": {
    "authority": "control",
    "since": 12,
    "capability": "rows-v1",
    "fields": {
      "expected_layout_revision": {
        "since": null,
        "capability": "layout-revision-fence-v1"
      }
    },
    "stream": null,
    "constraints": [
      "heights names every row of column exactly once; a stale row set, a height outside 100..1000, or fit with a sum other than 1000 is refused and changes nothing.",
      "transaction is echoed in the result and, as a decimal string, in the screen-changed delta.",
      "See spec/commands.md for the result object and error codes."
    ]
  },
  "set-screen-metadata": {
    "authority": "control",
    "since": 12,
    "capability": "screen-metadata-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-screen-pinned": {
    "authority": "control",
    "since": 12,
    "capability": "screen-metadata-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-session-icon": {
    "authority": "control",
    "since": 12,
    "capability": "session-icon-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-size-counts": {
    "authority": "control",
    "since": 12,
    "capability": "shared-sizing-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "At most one of client, lease, view or participant; none targets the caller's own view."
    ]
  },
  "set-size-policy": {
    "authority": "control",
    "since": 12,
    "capability": "shared-sizing-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Exactly one of surface or workspace."
    ]
  },
  "set-split-ratio": {
    "authority": "control",
    "since": 8,
    "capability": null,
    "fields": {
      "expected_layout_revision": {
        "since": null,
        "capability": "layout-revision-fence-v1"
      },
      "transaction": {
        "since": 9,
        "capability": "layout-undo-v1"
      }
    },
    "stream": null,
    "constraints": []
  },
  "set-tab-pinned": {
    "authority": "control",
    "since": 12,
    "capability": "tab-metadata-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-terminal-command-history": {
    "authority": "local-admin",
    "since": 12,
    "capability": "terminal-command-history-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Off by default and after a daemon restart.",
      "When on, finished OSC 133 shell commands are stored as deletable rows, read with list-terminal-commands.",
      "Lists hide rows older than retention_days at once; the daemon deletes them when it starts, on every store and retention change, and at the oldest row's expiry time."
    ]
  },
  "set-terminal-idle-policy": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-idle-close-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The policy is stored durably with the terminal and survives owner restarts.",
      "The owner closes the terminal, as close-terminal does, once it has had no attached view for idle_close_seconds; unattached time restarts at every attach and after an owner restart."
    ]
  },
  "set-terminal-keep": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-reap-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The keep flag is stored durably with the terminal and survives owner restarts.",
      "A terminal that is not kept is ended, as close-terminal does, once it has had no tab placement for the owner's reap grace period (default 30 seconds); a placement restored within the period cancels it."
    ]
  },
  "set-terminal-tail-pin": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-tail-pin-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Pins live in the owner's memory: an owner restart unpins every terminal and removes their tail entries.",
      "A pinned terminal publishes its last non-empty output line, without escapes, as the workspace status entry tail:<term id> at most twice a second; unpinning or the terminal's exit removes the entry."
    ]
  },
  "set-viewport-pane-width": {
    "authority": "control",
    "since": 9,
    "capability": "viewport-column-resize-v1",
    "fields": {
      "expected_layout_revision": {
        "since": null,
        "capability": "layout-revision-fence-v1"
      },
      "transaction": {
        "since": 9,
        "capability": "layout-undo-v1"
      }
    },
    "stream": null,
    "constraints": [
      "width must be finite."
    ]
  },
  "set-window-title": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "set-workspace-label": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-label-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "set-workspace-metadata": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-metadata-v1",
    "fields": {
      "keep_awake": {
        "since": 12,
        "capability": "workspace-keep-awake-v1"
      },
      "marked_unread": {
        "since": 12,
        "capability": "notification-mark-unread-v1"
      },
      "pinned": {
        "since": 12,
        "capability": "workspace-pin-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "shell-read": {
    "authority": "control",
    "since": 12,
    "capability": "shell-runs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Owner only (local Unix connection of the daemon's user bound to no agent, or the owner's signed Native link); others get forbidden.",
      "Waits at most 10 s (the default) for output after `after` or the command's end.",
      "Answers {output, next, truncated?, exit?} or {refused}: unknown_run, busy.",
      "See spec/commands.md for the result object."
    ]
  },
  "shell-run": {
    "authority": "control",
    "since": 12,
    "capability": "shell-runs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Owner only (local Unix connection of the daemon's user bound to no agent, or the owner's signed Native link); others get forbidden.",
      "Answers {run} or {refused}: too_many, folder_missing, spawn_failed, invalid.",
      "See spec/commands.md for the result object."
    ]
  },
  "shell-stop": {
    "authority": "control",
    "since": 12,
    "capability": "shell-runs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Owner only (local Unix connection of the daemon's user bound to no agent, or the owner's signed Native link); others get forbidden.",
      "Answers {} or {refused: unknown_run}."
    ]
  },
  "shutdown-daemon": {
    "authority": "local-admin",
    "since": 9,
    "capability": null,
    "fields": {
      "end_terminals": {
        "since": 12,
        "capability": "terminal-reap-v1"
      },
      "force": {
        "since": 10,
        "capability": "daemon-handoff-force-v1"
      },
      "hand_listener_to": {
        "since": 12,
        "capability": "daemon-takeover-v1"
      },
      "if_idle": {
        "since": 12,
        "capability": "daemon-stop-if-idle-v1"
      },
      "keep_layout": {
        "since": 12,
        "capability": "end-terminals-keep-layout-v1"
      },
      "restart": {
        "since": 12,
        "capability": null
      }
    },
    "stream": null,
    "constraints": [
      "pid and generation must match the latest identify result.",
      "force bypasses native-browser ownership only; the identity fence and trusted-local authority still apply.",
      "Clients must require daemon-handoff-force-v1 before sending force:true.",
      "end_terminals:true ends every terminal and removes its tabs before the handoff; without it terminal hosts stay alive for the next owner. Clients must require terminal-reap-v1 before sending end_terminals:true.",
      "keep_layout:true (with end_terminals:true) ends every terminal but keeps the tabs of placed terminals, so the next owner shows the same screens, splits and tabs, each dead until a frontend starts a new shell in it; keep_layout without end_terminals is refused. Clients must require end-terminals-keep-layout-v1 before sending keep_layout:true.",
      "The daemon exits only after the success response is queued.",
      "restart is repeated on the daemon-shutdown event, so an attached TUI reconnects after a restart and exits after a stop.",
      "Clients must require daemon-stop-if-idle-v1 before sending if_idle:true: an older daemon ignores the field and stops."
    ]
  },
  "sidebar-plugin": {
    "authority": "frontend",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "snapshot-request": {
    "authority": "frontend",
    "since": 12,
    "capability": "terminal-snapshot-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Requires a snapshot attach (attach-surface with snapshot ghostsnp) of the same surface on this connection, else not_attached.",
      "A request while a snapshot is pending collapses into it; at most one requested snapshot per viewer per 500 ms.",
      "Raw v12 form of the terminal channel message snapshot_request (sync-and-transport.md).",
      "reason, when present, is digest_mismatch, gap, generation_mismatch or attach; request_id is at most 128 bytes; otherwise invalid."
    ]
  },
  "split": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {
      "around": {
        "since": 12,
        "capability": "split-around-v1"
      },
      "before": {
        "since": 12,
        "capability": "split-before-v1"
      },
      "cwd": {
        "since": 12,
        "capability": "terminal-env-v1"
      },
      "env": {
        "since": 12,
        "capability": "terminal-env-v1"
      },
      "keep": {
        "since": 12,
        "capability": "terminal-reap-v1"
      },
      "kind": {
        "since": 12,
        "capability": "pane-browser-kind-v1"
      },
      "pane_id": {
        "since": 12,
        "capability": "split-client-keys-v1"
      },
      "shell_args": {
        "since": 12,
        "capability": "terminal-shell-args-v1"
      },
      "sizing": {
        "since": null,
        "capability": "split-sizing-policy-v1"
      },
      "split_id": {
        "since": 12,
        "capability": "split-client-split-id-v1"
      },
      "tab_id": {
        "since": 12,
        "capability": "split-client-keys-v1"
      },
      "terminal_id": {
        "since": 12,
        "capability": "terminal-placement-env-v1"
      },
      "url": {
        "since": 12,
        "capability": "pane-browser-kind-v1"
      }
    },
    "stream": null,
    "constraints": [
      "keep:true marks the new terminal kept, so the owner does not end it when it has no tab placement (terminal-reap-v1).",
      "terminal_id names the new terminal's host id so a caller can put it in env before the child starts; a malformed or existing id is rejected and nothing is created (terminal-placement-env-v1).",
      "kind \"browser\" requires a non-empty url and creates a browser pane at that url; url without kind \"browser\", an unknown kind, and cwd, env, keep, terminal_id or shell_args with kind \"browser\" are rejected and nothing is created (pane-browser-kind-v1).",
      "pane_id and tab_id are the caller-minted public ids of the new pane and its tab; a request that names pane_id (else terminal_id) is keyed by it: a retry of the same request returns the first result with replayed:true, another request with the same key is refused with creation.conflict, and an id that names an existing or deleted resource is refused with pane_id_exists or tab_id_exists before anything is created (split-client-keys-v1).",
      "split_id is the caller-minted public id of the split the request makes; every later layout names that split by it (the split node's split_id), and an id that names an existing or deleted resource is refused with split_id_exists before anything is created (split-client-split-id-v1).",
      "before:true puts the new pane before pane on the split axis (left of it for dir right, above it for dir down) in the one split commit, with the even ratio; the layout equals split then swap-pane, so a client that shows the split before the reply sends no swap (split-before-v1)."
    ]
  },
  "subscribe": {
    "authority": "frontend",
    "since": 5,
    "capability": null,
    "fields": {
      "surface": {
        "since": 9,
        "capability": "surface-subscribe-filter"
      },
      "tree_events": {
        "since": 7,
        "capability": null
      }
    },
    "stream": {
      "event_names": [
        "agent-changed",
        "bell",
        "client-attached",
        "client-changed",
        "client-detached",
        "client-list-invalidated",
        "config-reload-requested",
        "empty",
        "frontend-projection-changed",
        "layout-changed",
        "notification",
        "overflow",
        "pairing-requested",
        "pairing-resolved",
        "pane-added",
        "pane-closed",
        "program-status-changed",
        "screen-added",
        "screen-closed",
        "screen-renamed",
        "scroll-changed",
        "status",
        "surface-exited",
        "surface-output",
        "surface-resize-failed",
        "surface-resized",
        "tab-added",
        "tab-closed",
        "tab-renamed",
        "terminal-registry-changed",
        "title-changed",
        "tree-changed",
        "window-title-requested",
        "workspace-added",
        "workspace-closed",
        "workspace-moved",
        "workspace-renamed"
      ],
      "kind": "subscribe",
      "mode_field": "tree_events",
      "modes": {
        "coarse": [
          "tree-changed"
        ],
        "deltas": [
          "workspace-added",
          "workspace-closed",
          "workspace-renamed",
          "workspace-moved",
          "screen-added",
          "screen-closed",
          "screen-renamed",
          "pane-added",
          "pane-closed",
          "tab-added",
          "tab-closed",
          "tab-renamed",
          "tree-changed"
        ]
      },
      "ordering": "Response and event objects may interleave. Events preserve enqueue order per subscription. Delta workspace revisions are serialized in durable commit order; overflow ends the stream and requires resubscribe plus snapshot.",
      "terminal_event": null
    },
    "constraints": [
      "subscribe sends no initial tree snapshot.",
      "surface filtering occurs before the bounded mailbox."
    ]
  },
  "subscribe-activity": {
    "authority": "local-admin",
    "since": 12,
    "capability": "vm-activity-v1",
    "fields": {},
    "stream": {
      "event_names": [
        "activity-changed"
      ],
      "kind": "subscribe",
      "ordering": "Registration response with the current snapshot, then activity-changed after each change, at most one per second (leading edge plus one trailing event); no replay. Closing the connection ends the subscription.",
      "terminal_event": null
    },
    "constraints": [
      "Trusted local (Unix socket) connections only. The Cloud VM agent uses it to report activity for the idle pause (plans/cmux-next/cloud-automation.md 27).",
      "At most 16 subscribers."
    ]
  },
  "swap-pane": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  },
  "terminal-clipboard-reply": {
    "authority": "frontend",
    "since": 12,
    "capability": "terminal-clipboard-read-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Private frontend OSC 52 clipboard-read broker; deny by default, no resource or journal mutation. Only the verified cmux app's frontend connection (client kind frontend, origin user) may subscribe or reply; every other caller gets origin.forbidden. A request ID is an unguessable, single-use answer capability for the connection that received it. Clipboard text is never logged."
    ]
  },
  "terminal-clipboard-subscribe": {
    "authority": "frontend",
    "since": 12,
    "capability": "terminal-clipboard-read-v1",
    "fields": {},
    "stream": {
      "event_names": [
        "terminal-clipboard-read",
        "terminal-clipboard-read-cancelled"
      ],
      "kind": "subscribe",
      "ordering": "Registration response followed by targeted read requests and their cancellations; no replay. Closing the connection refuses its open reads.",
      "terminal_event": null
    },
    "constraints": [
      "Private frontend OSC 52 clipboard-read broker; deny by default, no resource or journal mutation. Only the verified cmux app's frontend connection (client kind frontend, origin user) may subscribe or reply; every other caller gets origin.forbidden. A request ID is an unguessable, single-use answer capability for the connection that received it. Clipboard text is never logged."
    ]
  },
  "terminal-command-context": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-command-context-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Read from the surface's screen when asked; nothing is read per output line and no command history is needed.",
      "Null without shell integration, on the alternate screen and while a command runs."
    ]
  },
  "terminal-events": {
    "authority": "control",
    "since": 9,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Consumers apply only contiguous revisions for one registry_id and generation."
    ]
  },
  "terminal-find": {
    "authority": "control",
    "since": 7,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only; matches newest first, named by history marker (spec/commands.md terminal-find)."
    ]
  },
  "terminal-history": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-snapshot-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "max_bytes defaults to 1048576 and must be 1..=8388608; at least one page is returned when any exists.",
      "A before marker of another marker_epoch or one that left scrollback is range_evicted.",
      "marker_epoch is required: the epoch of the caller's markers (from the snapshot event's marker_epoch or an earlier reply)."
    ]
  },
  "terminal-last-command": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-last-command-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Kept in memory only while terminal command history or workspace freeing is on; never for an incognito terminal.",
      "Null for a terminal without a live runtime and before its shell finished a command."
    ]
  },
  "terminal-ports": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-ports-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only.",
      "Read when the request arrives; the daemon keeps no poller or cache and never scans processes."
    ]
  },
  "terminal-read-range": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-snapshot-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "format is text (default; unwrapped lines joined with newline) or vt.",
      "Rows that left scrollback, or markers of another marker_epoch, answer range_evicted.",
      "max_bytes defaults to 1048576 and must be 1..=8388608; a longer range is cut at a character boundary and answers truncated: true.",
      "marker_epoch is required: the epoch of the caller's markers (from the snapshot event's marker_epoch or an earlier reply)."
    ]
  },
  "terminal-resources": {
    "authority": "control",
    "since": 12,
    "capability": "terminal-resources-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Omitted or null surfaces means every PTY surface.",
      "Read on request; the daemon keeps no sampler, cache, or timer."
    ]
  },
  "terminal-resume-command": {
    "authority": "control",
    "since": 12,
    "capability": "resume-command",
    "fields": {},
    "stream": null,
    "constraints": [
      "The resume command is stored durably with the terminal and survives owner restarts.",
      "When the owner respawns the terminal it types the command on the new prompt without a newline; it never runs on its own."
    ]
  },
  "undo-layout": {
    "authority": "control",
    "since": 9,
    "capability": "layout-undo-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Clients must reject incomplete or contradictory result variants."
    ]
  },
  "ungroup-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "ungroup-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "unpin-workspace": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "unregister-browser-provider": {
    "authority": "local-admin",
    "since": 10,
    "capability": "browser-provider-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Only the calling connection's provider lease is removed."
    ]
  },
  "unsave-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "unsave-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "saved-tab-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-bookmark": {
    "authority": "control",
    "since": 12,
    "capability": "bookmarks-v1",
    "fields": {
      "icon": {
        "since": 12,
        "capability": "bookmark-icon-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-browser-profile": {
    "authority": "control",
    "since": 12,
    "capability": "browser-profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-frontend-browser-tab": {
    "authority": "control",
    "since": 12,
    "capability": "frontend-browser-tabs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-personal-group": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-profile": {
    "authority": "control",
    "since": 12,
    "capability": "profiles-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-remote-terminal-tab": {
    "authority": "control",
    "since": 12,
    "capability": "remote-terminal-tabs-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-screen-group": {
    "authority": "control",
    "since": 12,
    "capability": "screen-groups-v1",
    "fields": {
      "icon": {
        "since": 12,
        "capability": "screen-group-icon-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-tab-group": {
    "authority": "control",
    "since": 12,
    "capability": "tab-groups-v1",
    "fields": {
      "icon": {
        "since": 12,
        "capability": "tab-group-icon-v1"
      }
    },
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "update-workspace-group": {
    "authority": "control",
    "since": 12,
    "capability": "workspace-groups-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "See spec/commands.md for the result object."
    ]
  },
  "url-open": {
    "authority": "local-admin",
    "since": 12,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Private frontend URL delivery; no resource or journal mutation. HTTP(S) only, exact projected terminal identity, 16 pending requests maximum, five-second expiry. A request ID is an ephemeral acknowledgement capability."
    ]
  },
  "url-open-claim": {
    "authority": "frontend",
    "since": 12,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Private frontend URL delivery; no resource or journal mutation. HTTP(S) only, exact projected terminal identity, 16 pending requests maximum, five-second expiry. A request ID is an ephemeral acknowledgement capability."
    ]
  },
  "url-open-result": {
    "authority": "frontend",
    "since": 12,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Private frontend URL delivery; no resource or journal mutation. HTTP(S) only, exact projected terminal identity, 16 pending requests maximum, five-second expiry. A request ID is an ephemeral acknowledgement capability."
    ]
  },
  "url-open-subscribe": {
    "authority": "frontend",
    "since": 12,
    "capability": null,
    "fields": {},
    "stream": {
      "event_names": [
        "url-open"
      ],
      "kind": "subscribe",
      "ordering": "Registration response followed by targeted requests; no replay. Closing the connection rejects its pending requests.",
      "terminal_event": null
    },
    "constraints": [
      "Private frontend URL delivery; no resource or journal mutation. HTTP(S) only, exact projected terminal identity, 16 pending requests maximum, five-second expiry. A request ID is an ephemeral acknowledgement capability."
    ]
  },
  "vault-env": {
    "authority": "local-admin",
    "since": 12,
    "capability": "vault-env-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "The verified native app or a local process of this user, with its own install token, as cloud-environment. action list/set/policy/rm/grants maps to GET /v1/vault/env, PUT /v1/vault/env/{name}, PUT /v1/vault/env/{name}/policy, DELETE /v1/vault/env/{name} or GET /v1/vault/grants. set takes the value; the daemon base64s and fingerprints it and wipes it. Replies carry names, revisions, policy and grants, never a value or fingerprint; diagnostics redact access_token and params. See spec/commands.md."
    ]
  },
  "vt-state": {
    "authority": "control",
    "since": 5,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "PTY surfaces only."
    ]
  },
  "wait-for": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": [
      "Blocks subsequent requests on this connection; SDKs should use a dedicated connection."
    ]
  },
  "ws-listen": {
    "authority": "local-admin",
    "since": 12,
    "capability": "ws-listen-v1",
    "fields": {},
    "stream": null,
    "constraints": [
      "Trusted local connections only. Opens (or reports) the owner's loopback page listener and writes its credential to <socket>.websocket.json (0600); returns url, pages and opened, never the credential. See spec/commands.md."
    ]
  },
  "zoom-pane": {
    "authority": "control",
    "since": 6,
    "capability": null,
    "fields": {},
    "stream": null,
    "constraints": []
  }
} as const;
export const EVENT_METADATA = {
  "activity-changed": {
    "since": 12,
    "capability": "vm-activity-v1",
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "agent-changed": {
    "since": 11,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "agent-cli-frame": {
    "since": 12,
    "capability": "agent-cli-hybrid-v1",
    "streams": [
      "attach-byte"
    ],
    "emission": "emitted"
  },
  "agent-cli-lean": {
    "since": 12,
    "capability": "agent-cli-hybrid-v2",
    "streams": [
      "attach-byte"
    ],
    "emission": "emitted"
  },
  "agent-inventory-changed": {
    "since": 12,
    "capability": "agent-inventory-watch-v1",
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "agent-inventory-watch-ended": {
    "since": 12,
    "capability": "agent-inventory-watch-v1",
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "agent-presence-changed": {
    "since": 12,
    "capability": "agent-presence-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "agent-session-share-changed": {
    "since": 12,
    "capability": "agent-session-share-events-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "apps-cloud-machine": {
    "since": 12,
    "capability": "apps-v1",
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "bell": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "bookmarks-changed": {
    "since": 12,
    "capability": "bookmarks-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "browser-state": {
    "since": 6,
    "capability": null,
    "streams": [
      "attach-browser"
    ],
    "emission": "emitted"
  },
  "chief-changed": {
    "since": 12,
    "capability": "chief-events-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "client-attached": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "client-changed": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "client-detached": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "client-disconnected-by": {
    "since": 12,
    "capability": null,
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "client-list-invalidated": {
    "since": 9,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "serialized-never-emitted"
  },
  "cloud-conversation-changed": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-conversation-live": {
    "since": 12,
    "capability": "cloud-chief-live-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-conversation-presence": {
    "since": 12,
    "capability": "cloud-conversation-presence-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-conversation-resynced": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-conversation-run-changed": {
    "since": 12,
    "capability": "cloud-conversation-runs-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-conversation-typing": {
    "since": 12,
    "capability": "cloud-conversation-typing-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-host-replica-needed": {
    "since": 12,
    "capability": "cloud-host-replica-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-inbox-changed": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-inbox-reset": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-mux-resynced": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-mux-wake": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-session-needed": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "cloud-subscription-state": {
    "since": 12,
    "capability": "cloud-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "colors-changed": {
    "since": 6,
    "capability": null,
    "streams": [
      "attach-byte"
    ],
    "emission": "emitted"
  },
  "config-reload-requested": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "conversation-changed": {
    "since": 12,
    "capability": "local-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "conversation-draft": {
    "since": 12,
    "capability": "conversation-draft-events-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "conversation-inbox-changed": {
    "since": 12,
    "capability": "conversation-inbox-state-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "conversation-live": {
    "since": 12,
    "capability": "chief-live-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "conversation-run-changed": {
    "since": 12,
    "capability": "conversation-runs-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "conversation-scheduled-changed": {
    "since": 12,
    "capability": "conversation-scheduled-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "conversation-typing": {
    "since": 12,
    "capability": "local-conversations-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "daemon-shutdown": {
    "since": 12,
    "capability": null,
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "detached": {
    "since": 5,
    "capability": null,
    "streams": [
      "attach-byte",
      "attach-render",
      "attach-browser"
    ],
    "emission": "emitted"
  },
  "device-setup-step": {
    "since": 12,
    "capability": null,
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "empty": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "feed-reports-changed": {
    "since": 12,
    "capability": "feed-client-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "feed-view-changed": {
    "since": 12,
    "capability": "feed-client-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "frame": {
    "since": 6,
    "capability": null,
    "streams": [
      "attach-browser"
    ],
    "emission": "emitted"
  },
  "frontend-projection-changed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "graphics-status": {
    "since": 10,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "history-changed": {
    "since": 12,
    "capability": "history-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "keybindings-changed": {
    "since": 12,
    "capability": "keybindings-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "layout-changed": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "machine-usage-changed": {
    "since": 12,
    "capability": "machine-usage-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "notification": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe",
      "attach-byte",
      "attach-browser"
    ],
    "emission": "emitted"
  },
  "output": {
    "since": 5,
    "capability": null,
    "streams": [
      "attach-byte"
    ],
    "emission": "emitted"
  },
  "overflow": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe",
      "attach-byte",
      "attach-render",
      "attach-browser"
    ],
    "emission": "emitted"
  },
  "pairing-requested": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "pairing-resolved": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "pane-added": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "pane-closed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "participant-avatar-changed": {
    "since": 12,
    "capability": "participant-avatars-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "personal-changed": {
    "since": 12,
    "capability": "profiles-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "phone-open-link": {
    "since": 12,
    "capability": null,
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "program-status-changed": {
    "since": 12,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "render-delta": {
    "since": 7,
    "capability": null,
    "streams": [
      "attach-render"
    ],
    "emission": "emitted"
  },
  "render-state": {
    "since": 7,
    "capability": null,
    "streams": [
      "attach-render"
    ],
    "emission": "emitted"
  },
  "resized": {
    "since": 6,
    "capability": null,
    "streams": [
      "attach-byte"
    ],
    "emission": "emitted"
  },
  "screen-added": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "screen-changed": {
    "since": 12,
    "capability": "screen-metadata-v1",
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "screen-closed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "screen-device-changed": {
    "since": 12,
    "capability": "screen-device-identity-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "screen-renamed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "scroll-changed": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe",
      "attach-byte",
      "attach-render",
      "attach-browser"
    ],
    "emission": "emitted"
  },
  "selection-changed": {
    "since": 12,
    "capability": "tree-selection-deltas-v1",
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "settings-changed": {
    "since": 12,
    "capability": "settings-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "sidebar-doc-changed": {
    "since": 12,
    "capability": "sidebar-doc-deltas-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "size-state": {
    "since": 12,
    "capability": "shared-sizing-v1",
    "streams": [
      "subscribe",
      "attach-byte",
      "attach-render"
    ],
    "emission": "emitted"
  },
  "stash-changed": {
    "since": 12,
    "capability": "stash-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "status": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "surface-exited": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "surface-output": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "surface-resize-failed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "surface-resized": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "tab-added": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "tab-changed": {
    "since": 12,
    "capability": "tab-metadata-v1",
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "tab-closed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "tab-renamed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "terminal-clipboard-read": {
    "since": 12,
    "capability": "terminal-clipboard-read-v1",
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "terminal-clipboard-read-cancelled": {
    "since": 12,
    "capability": "terminal-clipboard-read-v1",
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "terminal-input-unclaimed": {
    "since": 12,
    "capability": "terminal-input-while-creating-v1",
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "terminal-reaped": {
    "since": 12,
    "capability": "terminal-reap-v1",
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "terminal-registry-changed": {
    "since": 9,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "title-changed": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "tree-changed": {
    "since": 5,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "url-open": {
    "since": 12,
    "capability": null,
    "streams": [
      "control"
    ],
    "emission": "emitted"
  },
  "vt-state": {
    "since": 5,
    "capability": null,
    "streams": [
      "attach-byte"
    ],
    "emission": "emitted"
  },
  "window-title-requested": {
    "since": 6,
    "capability": null,
    "streams": [
      "subscribe"
    ],
    "emission": "emitted"
  },
  "workspace-added": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "workspace-changed": {
    "since": 12,
    "capability": "workspace-metadata-v1",
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "workspace-closed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "workspace-moved": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "workspace-presentation-changed": {
    "since": 12,
    "capability": "tree-selection-deltas-v1",
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  },
  "workspace-renamed": {
    "since": 7,
    "capability": null,
    "streams": [
      "subscribe-deltas"
    ],
    "emission": "emitted"
  }
} as const;
export type TypeSchema = Readonly<Record<string, unknown>>;
export interface CommandSchema {
  readonly request: TypeSchema;
  readonly result: TypeSchema;
}
export const TYPE_SCHEMAS: Readonly<Record<string, TypeSchema>> = {
  "ActivitySnapshot": {
    "additional_properties": false,
    "constraints": [
      "attached_clients counts attached connections whose set-client-info kind is tui, web, mac or frontend (a person's client); automation connections never count.",
      "live_agents counts agents whose state is working or blocked.",
      "last_user_input_at_ms is the wall-clock time of the newest keyboard, paste or mouse input from an attached client; null until the first.",
      "last_agent_action_at_ms is the wall-clock time of the newest agent hook commit or agent state report; null until the first.",
      "last_person_attach_at_ms is the wall-clock time a person's client (tui, web, mac or frontend) last attached; absent from daemons without the vm-activity-echo-v1 capability, null until the first.",
      "echo_input_at_ms and echo_at_ms pair the first person input after that attach with the first terminal output that followed it on the same terminal (input-to-echo timing); null until measured, reset by the next person attach.",
      "Times and counts only: no content and no surface ids."
    ],
    "fields": {
      "attached_clients": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "echo_at_ms": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "echo_input_at_ms": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "last_agent_action_at_ms": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "last_person_attach_at_ms": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "last_user_input_at_ms": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "live_agents": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "ActivitySubscribeResult": {
    "additional_properties": false,
    "fields": {
      "activity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ActivitySnapshot"
        }
      }
    },
    "kind": "object"
  },
  "AgentPresenceActivity": {
    "kind": "enum",
    "values": [
      "thinking",
      "editing",
      "reading",
      "running",
      "browsing",
      "computer_use",
      "waiting"
    ]
  },
  "AgentRecord": {
    "additional_properties": false,
    "fields": {
      "agent": {
        "description": "Adapter identity (`claude`, `codex`, ...) when a hook claimed the terminal; null for socket-only reports.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "agent_session_id": {
        "description": "The harness's own session id that the agent's hooks reported (`claude`, `codex` session ids), checked to `[A-Za-z0-9._:-]` and at most 256 bytes; null when no hook reported one or it isn't portable (a session-less adapter's local token). Hook reports keep `session` for a human label, so clients find a terminal's agent session by this.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "last_prompt": {
        "description": "The terminal agent's last prompt (at most 200 characters), kept in daemon memory only: never journaled or persisted; null when none since the agent started or the daemon restarted.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "session": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "since_ms": {
        "description": "When the agent entered `state` (Unix ms). A report that keeps the state keeps it; after a daemon restart it is the last report's time. Absent from older senders: use `updated_at_ms`.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "source": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "AgentSource"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "AgentState"
        }
      },
      "status": {
        "description": "What the person sees: `working`, `blocked`, `done` (the agent finished a turn and no client has shown its tab since; `state` is `idle` then), `idle` or `unknown`; null for an ended session (`state` `done`). Reading never clears `done`; a frontend's tab acknowledgement does. Absent from older daemons: use `state`.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "AgentState"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "terminal_id": {
        "description": "The terminal's public id (`term_…`). The record's `surface` is the terminal's first tab placement; a client finds every tab that shows the terminal by this id, whatever surface a restore or a reopen gave the tab.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "updated_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "AgentReportSource": {
    "kind": "enum",
    "values": [
      "socket",
      "hook"
    ]
  },
  "AgentSessionSource": {
    "additional_properties": false,
    "fields": {
      "harness": {
        "default": null,
        "description": "The agent kind the chat was started with.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "host": {
        "description": "install: and the stable install id of the machine whose acpmux runs the session, or chief: and the 8 lowercase hex digit id of the Chief home whose own acpmux runs it.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "host_name": {
        "default": null,
        "description": "Display name of the host machine: 1 to 255 bytes, no control characters.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "session": {
        "default": null,
        "description": "The acpmux session id; null for a new chat until bind-conversation-tab-session.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "AgentSource": {
    "kind": "enum",
    "values": [
      "plugin",
      "detected",
      "socket",
      "hook"
    ]
  },
  "AgentState": {
    "kind": "enum",
    "values": [
      "working",
      "blocked",
      "idle",
      "done",
      "unknown"
    ]
  },
  "AppliedPane": {
    "additional_properties": false,
    "fields": {
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "ApplyLayoutResult": {
    "additional_properties": false,
    "fields": {
      "panes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "AppliedPane"
          },
          "kind": "array"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "AttachedViewOutcomeResult": {
    "additional_properties": false,
    "fields": {
      "outcome": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ViewAttachmentOutcome"
        }
      }
    },
    "kind": "object"
  },
  "AttachedViewResizeResult": {
    "additional_properties": false,
    "fields": {
      "accepted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "outcome": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ViewAttachmentOutcome"
        }
      },
      "participant": {
        "capability": "shared-sizing-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "reservation_id": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "Base64": {
    "kind": "alias",
    "target": {
      "kind": "scalar",
      "name": "string"
    }
  },
  "Bookmark": {
    "additional_properties": true,
    "fields": {
      "browser_profile_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "created_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "favicon_key": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "icon": {
        "capability": "bookmark-icon-v1",
        "description": "Folders only, capability bookmark-icon-v1: one emoji, an SF Symbol name, image:sha256-{hex} or svg:sha256-{hex}.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "description": "`bm_` and 32 lowercase hex digits.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "description": "Dense 0-based position among the node's siblings.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kind": {
        "description": "Known values: url, folder. Other values are future kinds.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "last_used_ms": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "parent": {
        "description": "`bar`, `other`, or a folder's id.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "source_key": {
        "description": "Folders only.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "description": "url nodes.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "BookmarkChangeResult": {
    "additional_properties": true,
    "fields": {
      "bookmark": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Bookmark"
        }
      },
      "changed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "replayed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "BookmarkImportNode": {
    "additional_properties": false,
    "fields": {
      "children": {
        "description": "A folder's nodes.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "BookmarkImportNode"
          },
          "kind": "array"
        }
      },
      "created_ms": {
        "description": "Defaults to now.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kind": {
        "description": "url or folder.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "description": "Required for a url node; refused for a folder.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "BrowserFrame": {
    "additional_properties": false,
    "fields": {
      "data": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "height": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "BrowserHostProviderResult": {
    "additional_properties": false,
    "fields": {
      "host_pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "listener_pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "secret": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "socket": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "BrowserProviderAuthentication": {
    "kind": "enum",
    "values": [
      "none",
      "bearer"
    ]
  },
  "BrowserProviderHosting": {
    "kind": "enum",
    "values": [
      "daemon",
      "native"
    ]
  },
  "BrowserProviderSnapshot": {
    "additional_properties": false,
    "constraints": [
      "available is true exactly when provider_id, endpoint, authentication, and clients are present.",
      "Provider bearer tokens are accepted only during registration and are never returned."
    ],
    "fields": {
      "authentication": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "BrowserProviderAuthentication"
        }
      },
      "available": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "clients": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "endpoint": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "hosting": {
        "capability": "browser-provider-native-hosting-v1",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "BrowserProviderHosting"
        }
      },
      "provider_id": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "targets": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "BrowserProviderTarget"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "BrowserProviderTarget": {
    "additional_properties": false,
    "fields": {
      "tab_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "target_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "BrowserProviderUnregisterResult": {
    "additional_properties": false,
    "fields": {
      "removed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "CellPixelFailure": {
    "additional_properties": false,
    "fields": {
      "error": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "CellPixelResize": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "reservation_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "CellPixelSurface": {
    "additional_properties": false,
    "fields": {
      "height_px": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "width_px": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "ChiefWorkAgent": {
    "additional_properties": false,
    "fields": {
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "startedAt": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "working",
            "waiting",
            "idle",
            "failed"
          ]
        }
      },
      "task": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "updatedAt": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ChiefWorkTask": {
    "additional_properties": false,
    "fields": {
      "command": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "detail": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "endedAt": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "sessionId": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "startedAt": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "status": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "running",
            "done",
            "failed",
            "cancelled",
            "unknown"
          ]
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ClientInfo": {
    "additional_properties": false,
    "fields": {
      "attached": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "capabilities": {
        "description": "The capabilities this connection declared in set-client-info that the daemon recognized, sorted (for example agent-cli-hybrid-v1). Absent from daemons older than this field.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "client": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "connected_seconds": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kind": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "self": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "sizes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ClientSize"
          },
          "kind": "array"
        }
      },
      "transport": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ClientTransport"
        }
      }
    },
    "kind": "object"
  },
  "ClientSize": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "rows": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "size_participating": {
        "nullable": false,
        "presence": "required",
        "since": 10,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "ClientTransport": {
    "kind": "enum",
    "values": [
      "local",
      "unix",
      "ws"
    ]
  },
  "CloseReason": {
    "kind": "enum",
    "values": [
      "session_end"
    ]
  },
  "CloseSizingPolicy": {
    "additional_properties": false,
    "fields": {
      "even": {
        "default": false,
        "description": "Equalize the surviving same-axis split chain of each closed pane when the screen is unzoomed after removal.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "fit_columns": {
        "default": false,
        "description": "Rescale surviving scrolling columns equally across the viewport when they fit before the close.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "CloseTerminalResult": {
    "additional_properties": false,
    "fields": {
      "already_closed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "closed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": true
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "CloudConversationPresenceParticipant": {
    "additional_properties": false,
    "fields": {
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "viewing": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "ColorHex": {
    "kind": "alias",
    "target": {
      "kind": "scalar",
      "name": "string"
    }
  },
  "ColumnDock": {
    "additional_properties": true,
    "fields": {
      "allow_tabs": {
        "description": "`pinned-dock-v1`: a pinned column takes more tabs; omitted when false.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "edge": {
        "description": "left or right (`dock-columns-v1`), top or bottom (also `edge-docks-v1`).",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColumnDockEdge"
        }
      },
      "mode": {
        "description": "`docked` takes its width out of the scrolling area; `overlay` floats above the scrolling columns.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColumnDockMode"
        }
      },
      "permanent": {
        "description": "`permanent-dock-v1`: the column stays docked on `edge` for every client; omitted when false.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "pinned": {
        "description": "`pinned-dock-v1`: a pinned column (the Home dock); omitted when false.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "role": {
        "description": "`dock-column-role-v1`: what the column is for; omitted when unset.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ColumnDockRole"
        }
      }
    },
    "kind": "object"
  },
  "ColumnDockEdge": {
    "kind": "enum",
    "values": [
      "left",
      "right",
      "top",
      "bottom"
    ]
  },
  "ColumnDockMode": {
    "kind": "enum",
    "values": [
      "docked",
      "overlay"
    ]
  },
  "ColumnDockRole": {
    "kind": "enum",
    "values": [
      "agent_chat"
    ]
  },
  "ColumnMoveDirection": {
    "kind": "enum",
    "values": [
      "left",
      "right"
    ]
  },
  "ColumnPin": {
    "additional_properties": false,
    "fields": {
      "edge": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "mode": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "role": {
        "capability": "dock-column-role-v1",
        "default": null,
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ColumnSide": {
    "kind": "enum",
    "values": [
      "left",
      "right"
    ]
  },
  "ConversationChange": {
    "additional_properties": true,
    "fields": {
      "conversation": {
        "description": "kind conversation.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ConversationSummary"
        }
      },
      "kind": {
        "description": "Known values: message and message-updated (message), read-cursor (participant, seq), conversation (conversation). A change of another kind keeps its fields in the additional properties.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "message": {
        "description": "kind message or message-updated.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ConversationMessage"
        }
      },
      "participant": {
        "description": "kind read-cursor.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "seq": {
        "description": "kind read-cursor.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ConversationImportMessage": {
    "additional_properties": false,
    "fields": {
      "author": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "client_msg_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "created_at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "parts": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ConversationPart"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ConversationMessage": {
    "additional_properties": false,
    "fields": {
      "answers": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "answers_pending": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "author": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "client_msg_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "created_at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "edited_at": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "parts": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ConversationPart"
          },
          "kind": "array"
        }
      },
      "reactions": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ConversationReaction"
          },
          "kind": "array"
        }
      },
      "reply_to": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ConversationPartRef"
        }
      },
      "retracted_at": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "thread": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ConversationThreadState"
        }
      },
      "thread_root": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationPart": {
    "additional_properties": true,
    "fields": {
      "host": {
        "description": "type work.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "preview": {
        "description": "type work: the reply preview (a string). type attachment (local-attachments-v1): an image's preview object {hash, mime_type, byte_count}.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "runs": {
        "description": "type text.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ConversationTextRun"
          },
          "kind": "array"
        }
      },
      "session": {
        "description": "type work.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "status": {
        "description": "type work. Known values: running, done, failed, waiting.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "text": {
        "description": "type text.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "type": {
        "description": "Known values: text (text, runs), work (session, host, status, preview) and, with local-attachments-v1, attachment (hash, name, mime_type, byte_count, width, height, duration_ms, poster, preview) and link_preview (url, title, site, image; see spec/commands.md). A part of another type keeps its fields in the additional properties.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationPartRef": {
    "additional_properties": false,
    "fields": {
      "message_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "part_index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "ConversationParticipant": {
    "additional_properties": false,
    "fields": {
      "acp_session": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "agent_class": {
        "description": "Known values: mux, agent. Other values are future classes.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "display_name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "kind": {
        "description": "Known values: human, agent. Other values are future kinds.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationReaction": {
    "additional_properties": false,
    "fields": {
      "at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "author": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ConversationReactionKind"
        }
      },
      "part_index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "ConversationReactionKind": {
    "additional_properties": true,
    "fields": {
      "emoji": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "tapback": {
        "description": "Known values: love, like, dislike, laugh, emphasize, question.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationSearchHit": {
    "additional_properties": false,
    "fields": {
      "author": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "created_at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "message_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "snippet": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationSummary": {
    "additional_properties": false,
    "fields": {
      "created_at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "last_message": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ConversationMessage"
        }
      },
      "last_seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "marked_unread": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "owner": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "participants": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ConversationParticipant"
          },
          "kind": "array"
        }
      },
      "pin_position": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pinned": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "read_cursors": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "map",
          "values": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "rev": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "updated_at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationTabRecord": {
    "additional_properties": false,
    "fields": {
      "agent_session": {
        "capability": "agent-session-tabs-v1",
        "description": "Agent session source (agent-session-tabs-v1); exclusive with the other sources.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "AgentSessionSource"
        }
      },
      "conversation": {
        "description": "Conversation source: a conv_ id, with owner.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "owner": {
        "description": "Conversation source: local or cloud.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "page": {
        "capability": "page-tabs-v1",
        "description": "Page source (page-tabs-v1): the id of one of the app's own pages; exclusive with the other sources.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "route": {
        "capability": "page-tab-route-v1",
        "description": "What the page shows (page-tab-route-v1): a viewer's file or folder or a page's sub-view, 1 to 4096 bytes without control characters; only with page.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationTabSplit": {
    "additional_properties": false,
    "fields": {
      "around": {
        "capability": "split-around-v1",
        "default": null,
        "description": "The split the new split wraps whole, as split-around-v1 on split: pane must be that split's last pane and direction right or down.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "direction": {
        "description": "The side of pane the new pane takes: right, down, left or up.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pane_id": {
        "default": null,
        "description": "Caller-minted public id of the new pane (pane_ and 32 hex digits), as split-client-keys-v1; refused when it exists or ever existed.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "sizing": {
        "capability": "split-sizing-policy-v1",
        "default": null,
        "description": "Atomic split sizing policy applied in the same layout commit (even or halve).",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "SplitSizingPolicy"
        }
      },
      "split_id": {
        "default": null,
        "description": "Caller-minted public id of the new split (split_ and 32 hex digits), as split-client-split-id-v1; refused when it exists or ever existed.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationTextRun": {
    "additional_properties": false,
    "fields": {
      "length": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "link": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "mention": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "start": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "ConversationThreadResolution": {
    "additional_properties": false,
    "fields": {
      "at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "by": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ConversationThreadState": {
    "additional_properties": false,
    "fields": {
      "owner": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "resolved": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ConversationThreadResolution"
        }
      },
      "title": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ConversationThreadStatus": {
    "kind": "enum",
    "values": [
      "open",
      "resolved"
    ]
  },
  "ConversationThreadSummary": {
    "additional_properties": false,
    "fields": {
      "authors": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "last_reply_at": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "last_reply_seq": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "owner": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "reply_count": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "resolved_at": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "resolved_by": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "root": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "status": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ConversationThreadStatus"
        }
      },
      "title": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "CopyResult": {
    "additional_properties": false,
    "fields": {
      "mode": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "screen",
            "selection",
            "scrollback"
          ]
        }
      },
      "text": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "CursorStyle": {
    "kind": "enum",
    "values": [
      "block",
      "underline",
      "bar"
    ]
  },
  "DeadPane": {
    "additional_properties": false,
    "fields": {
      "dead": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": true
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "DeclarativeLayout": {
    "kind": "tagged_union",
    "tag": "type",
    "variants": {
      "leaf": {
        "additional_properties": false,
        "fields": {
          "command": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "items": {
                "kind": "scalar",
                "name": "string"
              },
              "kind": "array",
              "min_items": 1
            }
          },
          "cwd": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "type": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "leaf"
            }
          }
        },
        "kind": "object"
      },
      "split": {
        "additional_properties": false,
        "fields": {
          "a": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "DeclarativeLayout"
            }
          },
          "b": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "DeclarativeLayout"
            }
          },
          "dir": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "SplitDirection"
            }
          },
          "ratio": {
            "constraints": [
              {
                "clamped_maximum": 0.95,
                "clamped_minimum": 0.05
              }
            ],
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "float32"
            }
          },
          "type": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "split"
            }
          }
        },
        "kind": "object"
      },
      "stack": {
        "additional_properties": false,
        "fields": {
          "expanded": {
            "constraints": [
              "Must identify a member of panes."
            ],
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "Id"
            }
          },
          "panes": {
            "nullable": false,
            "presence": "required",
            "type": {
              "items": {
                "kind": "ref",
                "name": "Id"
              },
              "kind": "array",
              "min_items": 1
            }
          },
          "type": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "stack"
            }
          }
        },
        "kind": "object"
      }
    }
  },
  "DetachClientTarget": {
    "kind": "opaque_json",
    "reason": "A uint64 client id or a shared-sizing participant id string."
  },
  "DetachReason": {
    "kind": "enum",
    "values": [
      "network",
      "disconnected-by",
      "host-shutdown",
      "superseded"
    ]
  },
  "EmptyResult": {
    "additional_properties": false,
    "fields": {},
    "kind": "object"
  },
  "ExportLayoutResult": {
    "additional_properties": false,
    "fields": {
      "layout": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Layout"
        }
      },
      "panes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ExportedPane"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ExportedPane": {
    "additional_properties": false,
    "fields": {
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "surfaces": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "FloatingPane": {
    "additional_properties": false,
    "fields": {
      "h": {
        "description": "The height, 0 to 1.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      },
      "pane": {
        "description": "floating-panes-v1: the pane, still a leaf of the screen's layout; x, y, w and h are its frame as fractions of the screen's pane area.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "w": {
        "description": "The width, 0 to 1.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      },
      "x": {
        "description": "The left edge, 0 to 1.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      },
      "y": {
        "description": "The top edge, 0 to 1.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      }
    },
    "kind": "object"
  },
  "FocusDirectionResult": {
    "additional_properties": false,
    "fields": {
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "FrontendFocusTarget": {
    "kind": "enum",
    "values": [
      "pane",
      "machine_rail",
      "workspace_rail",
      "tabs_rail",
      "projection_rail"
    ]
  },
  "FrontendJournalEvent": {
    "kind": "tagged_union",
    "tag": "kind",
    "variants": {
      "focus": {
        "additional_properties": false,
        "fields": {
          "content_id": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "event_id": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "frontend_projection_id": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "generation": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "kind": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "focus"
            }
          },
          "pane_id": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "screen_id": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "tab_id": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "target": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "FrontendFocusTarget"
            }
          },
          "workspace_id": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "kind": "object"
      },
      "resize": {
        "additional_properties": false,
        "fields": {
          "cell_height": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "uint16"
            }
          },
          "cell_width": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "uint16"
            }
          },
          "cols": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "uint16"
            }
          },
          "event_id": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "frontend_projection_id": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "generation": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "kind": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "resize"
            }
          },
          "rows": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "uint16"
            }
          }
        },
        "kind": "object"
      },
      "viewport": {
        "additional_properties": false,
        "fields": {
          "event_id": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "frontend_projection_id": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "generation": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "kind": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "viewport"
            }
          },
          "offset": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "uint64"
            }
          },
          "screen_id": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "settled": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "boolean"
            }
          },
          "target": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "uint64"
            }
          }
        },
        "kind": "object"
      }
    }
  },
  "FrontendProjection": {
    "additional_properties": false,
    "fields": {
      "frontend": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "projection": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "projection_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "replayed": {
        "default": false,
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "schema_version": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "scope": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "subject_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "GetCellPixelsResult": {
    "additional_properties": false,
    "fields": {
      "height_px": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surfaces": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "CellPixelSurface"
          },
          "kind": "array"
        }
      },
      "width_px": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "GetHostSizePolicyResult": {
    "additional_properties": false,
    "fields": {
      "mac_participants": {
        "constraints": [
          "Size-state participant ids of the surface's terminal that are this host's own views; empty without surface."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "policy": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "HostSizePolicy"
        }
      }
    },
    "kind": "object"
  },
  "GetSizeStateResult": {
    "additional_properties": false,
    "fields": {
      "self_participant": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "SizeState"
        }
      }
    },
    "kind": "object"
  },
  "GuestUrlAcknowledgeResult": {
    "additional_properties": false,
    "fields": {
      "accepted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "GuestUrlClaimResult": {
    "additional_properties": false,
    "fields": {
      "claimed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "GuestUrlOpenResult": {
    "additional_properties": false,
    "fields": {
      "opened": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "GuestUrlSubscribeResult": {
    "additional_properties": false,
    "fields": {
      "url_open_ready": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "HistorySearchHit": {
    "additional_properties": false,
    "fields": {
      "at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int64"
        }
      },
      "highlights": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "HistorySearchRange"
          },
          "kind": "array"
        }
      },
      "key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "position": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int64"
        }
      },
      "snippet": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "target": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "HistorySearchRange": {
    "additional_properties": false,
    "fields": {
      "end": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "start": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "HomeChiefState": {
    "kind": "enum",
    "values": [
      "working",
      "waiting",
      "idle"
    ]
  },
  "HomeInboxKind": {
    "kind": "enum",
    "values": [
      "chief",
      "direct",
      "channel",
      "group"
    ]
  },
  "HomeInboxRow": {
    "additional_properties": false,
    "fields": {
      "activity_at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "chief": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "chief_state": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "HomeChiefState"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "HomeInboxKind"
        }
      },
      "last_author": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "marked_unread": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "muted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "owner": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pin_position": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pinned": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "preview": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "unread": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "HostSizeMode": {
    "kind": "enum",
    "values": [
      "smallest",
      "mac",
      "latest",
      "priority"
    ]
  },
  "HostSizePolicy": {
    "additional_properties": false,
    "fields": {
      "mode": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "HostSizeMode"
        }
      },
      "order": {
        "constraints": [
          "Device tokens, highest first: mac (this host's own views) or device:<id>; at most 32."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "HostSizePolicyRequest": {
    "additional_properties": false,
    "fields": {
      "mode": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "HostSizeMode"
        }
      },
      "order": {
        "constraints": [
          "Device tokens, highest first: mac or device:<id> (1 to 128 of [A-Za-z0-9_.:-]); at most 32. Omitted keeps the stored order."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "Id": {
    "kind": "alias",
    "target": {
      "kind": "scalar",
      "name": "uint64"
    }
  },
  "IdMapping": {
    "additional_properties": false,
    "fields": {
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "workspace",
            "screen",
            "pane",
            "surface"
          ]
        }
      },
      "short_id": {
        "constraints": [
          {
            "pattern": "^[a-z0-9]{6}$"
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "IdentifyRestore": {
    "additional_properties": false,
    "fields": {
      "done": {
        "constraints": [
          "Units of the phase done (agent_roster: journal rows folded); null when the phase does not count."
        ],
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "elapsed_ms": {
        "constraints": [
          "Milliseconds since the owner bound its socket and began the restore."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "last_advance_ms": {
        "constraints": [
          "When the restore last advanced (a new phase or a new done count), in milliseconds since it began."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "phase": {
        "constraints": [
          "The restore step running now: registry_open, schema, migrations, integrity, snapshot, agent_roster, mux_build, browsers, host_adoption, reconcile or finish. Clients show an unknown name as is."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "total": {
        "constraints": [
          "Units of the phase in all; null when unknown."
        ],
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "IdentifyResult": {
    "additional_properties": false,
    "fields": {
      "api_revision": {
        "constraints": [
          "The API revision this daemon reads and writes natively (cmux-tui/spec/api-compat.json). Absent on daemons from before revisions. Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "api_version": {
        "constraints": [
          "The newest dated API version this daemon serves (YYYY-MM-DD; cmux-tui/spec/api-versioning.md). Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "app": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cmux-tui"
        }
      },
      "build_commit": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "build_id": {
        "capability": "daemon-build-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "build_time": {
        "constraints": [
          "Unix seconds of the source commit this daemon was built from; null when unknown. A client that updates the machine compares it with its own to never move the machine back to an older build. Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "capabilities": {
        "default": [],
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "cli_path": {
        "capability": "daemon-build-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "crate_version": {
        "constraints": [
          "The cmux-tui crate version; `version` is the npm/PyPI release (equal in app and local builds). Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "daemon_handoff": {
        "nullable": false,
        "presence": "required",
        "since": 9,
        "type": {
          "kind": "literal",
          "value": 1
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "ghostty_commit": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "install": {
        "constraints": [
          "How this daemon's binary was installed: npm, pypi, app or other. Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "launch_snapshot_path": {
        "capability": "launch-snapshot-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "lifecycle_ready": {
        "default": true,
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "machine_capabilities": {
        "default": [],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "machine_device": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "machine_id": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "machine_name": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "machine_platform": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "MachinePlatform"
        }
      },
      "machine_symbol": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "min_api_revision": {
        "constraints": [
          "The oldest API revision this daemon translates to and from for a client that declares it with set-client-info. Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "min_api_version": {
        "constraints": [
          "The oldest dated API version this daemon still serves for a client that pins it with set-client-info api_version. Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "protocol": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "restore": {
        "constraints": [
          "Only with identify {restore_progress: true}, and only while the owner restores its session (lifecycle_ready false): what the restore does now. A restore that advances moves last_advance_ms; one that hangs keeps it while elapsed_ms grows."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "IdentifyRestore"
        }
      },
      "screen_device_id": {
        "capability": "machine-identity-v1",
        "constraints": [
          "The authenticated cmux Remote worker's independently generated screen UUID; present only with identify {machine_metadata: true}, and null when no worker screen identity is currently available."
        ],
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "session": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "session_id": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "update_command": {
        "constraints": [
          "The command that updates this daemon's install (npm and PyPI only), for a client's version-skew refusal. Only with identify {revisions: true}."
        ],
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "version": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "IdsResult": {
    "additional_properties": false,
    "fields": {
      "ids": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "IdMapping"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "JsonValue": {
    "kind": "opaque_json",
    "reason": "The wire field intentionally carries a frontend-authored or runtime-authored arbitrary JSON document."
  },
  "KittyGraphicsState": {
    "additional_properties": false,
    "fields": {
      "alternate_next_image_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "alternate_replay_next_image_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "image_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "images": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "inflight_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "placements": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "primary_next_image_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "primary_replay_next_image_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "replay_cursor_offset": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "KittyImageAlias": {
    "additional_properties": false,
    "fields": {
      "image_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "image_number": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "Layout": {
    "kind": "tagged_union",
    "tag": "type",
    "variants": {
      "leaf": {
        "additional_properties": false,
        "fields": {
          "pane": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "Id"
            }
          },
          "type": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "leaf"
            }
          }
        },
        "kind": "object"
      },
      "split": {
        "additional_properties": false,
        "fields": {
          "a": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "Layout"
            }
          },
          "b": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "Layout"
            }
          },
          "dir": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "SplitDirection"
            }
          },
          "ratio": {
            "constraints": [
              {
                "maximum": 0.95,
                "minimum": 0.05
              }
            ],
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "float32"
            }
          },
          "split": {
            "description": "Stable for the lifetime of this split node.",
            "nullable": false,
            "presence": "optional",
            "since": 8,
            "type": {
              "kind": "ref",
              "name": "Id"
            }
          },
          "split_id": {
            "capability": "split-client-split-id-v1",
            "description": "The split's public id (split_ and 32 hex digits): stable across daemon restarts, and the caller-minted split_id of the split request that made it.",
            "nullable": false,
            "presence": "optional",
            "since": 12,
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "type": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "split"
            }
          }
        },
        "kind": "object"
      },
      "stack": {
        "additional_properties": false,
        "fields": {
          "expanded": {
            "constraints": [
              "Must identify a member of panes."
            ],
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "ref",
              "name": "Id"
            }
          },
          "panes": {
            "nullable": false,
            "presence": "required",
            "type": {
              "items": {
                "kind": "ref",
                "name": "Id"
              },
              "kind": "array",
              "min_items": 1
            }
          },
          "type": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "stack"
            }
          }
        },
        "kind": "object"
      }
    }
  },
  "LayoutColumnNode": {
    "additional_properties": false,
    "fields": {
      "dock": {
        "description": "dock-columns-v1: the viewport edge the column is pinned to.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "ColumnDock"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "layout": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Layout"
        }
      },
      "rows": {
        "description": "rows-v1: only for a column with two or more rows.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "LayoutRowNode"
          },
          "kind": "array"
        }
      },
      "width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      }
    },
    "kind": "object"
  },
  "LayoutRowNode": {
    "additional_properties": false,
    "fields": {
      "height": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "layout": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Layout"
        }
      }
    },
    "kind": "object"
  },
  "LayoutSizePaneWidth": {
    "additional_properties": false,
    "fields": {
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "width": {
        "constraints": [
          {
            "maximum": 1.0,
            "minimum": 0.1
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float32"
        }
      }
    },
    "kind": "object"
  },
  "LayoutSizeSplitRatio": {
    "additional_properties": false,
    "fields": {
      "ratio": {
        "constraints": [
          {
            "clamped_maximum": 0.95,
            "clamped_minimum": 0.05
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float32"
        }
      },
      "split": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "LayoutSizeValue": {
    "kind": "untagged_union",
    "variants": [
      {
        "kind": "ref",
        "name": "LayoutSizeSplitRatio"
      },
      {
        "kind": "ref",
        "name": "LayoutSizePaneWidth"
      }
    ]
  },
  "LayoutUndoConfirmationRequired": {
    "additional_properties": false,
    "fields": {
      "closes_panes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "confirmation_required": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": true
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "undone": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": false
        }
      }
    },
    "kind": "object"
  },
  "LayoutUndoResult": {
    "kind": "untagged_union",
    "variants": [
      {
        "kind": "ref",
        "name": "LayoutUndoUndone"
      },
      {
        "kind": "ref",
        "name": "LayoutUndoConfirmationRequired"
      }
    ]
  },
  "LayoutUndoUndone": {
    "additional_properties": false,
    "fields": {
      "confirmation_required": {
        "default": false,
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "literal",
          "value": false
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "undone": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": true
        }
      }
    },
    "kind": "object"
  },
  "ListAgentsResult": {
    "additional_properties": false,
    "fields": {
      "agents": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "AgentRecord"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ListPersonalKnown": {
    "additional_properties": false,
    "fields": {
      "personal_revision": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "registry_id": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ListTerminalsResult": {
    "additional_properties": false,
    "fields": {
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "terminals": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "TerminalRecord"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ListWorkspacesHave": {
    "additional_properties": false,
    "fields": {
      "digests": {
        "constraints": [
          "The h of each of those rows, 20 characters each, in the order of ids."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "ids": {
        "constraints": [
          "The id of each workspace row the client holds."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ListWorkspacesKnown": {
    "additional_properties": false,
    "fields": {
      "generation": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pane_revision": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "registry_id": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "tree_revision": {
        "constraints": [
          "Opaque; from the tree_revision of the last whole tree."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_revision": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ListWorkspacesSince": {
    "additional_properties": false,
    "fields": {
      "epoch": {
        "constraints": [
          "Opaque; the epoch of the last reply applied (\"\" when none)."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "seq": {
        "constraints": [
          "The seq of the last reply applied (0 when none)."
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ListWorkspacesSnapshot": {
    "kind": "opaque_json",
    "reason": "true to take a snapshot on the first page, false for none, or the snapshot id string the first page named."
  },
  "LivePane": {
    "additional_properties": false,
    "fields": {
      "active_tab": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "focused_at": {
        "default": 0,
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "resource_id": {
        "description": "The pane's public id.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "short_id": {
        "constraints": [
          {
            "pattern": "^[a-z0-9]{6}$"
          }
        ],
        "nullable": false,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "tab_groups": {
        "description": "The pane's tab group runs.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "TabGroupRun"
          },
          "kind": "array"
        }
      },
      "tabs": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Tab"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "MachineListeningTcpResult": {
    "additional_properties": false,
    "constraints": [
      "The daemon runs only a fixed socket-listing command; callers cannot supply command text.",
      "The output is limited to 524288 bytes."
    ],
    "fields": {
      "stdout": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "MachinePlatform": {
    "additional_properties": false,
    "fields": {
      "arch": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "os": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "MachineUsage": {
    "additional_properties": false,
    "constraints": [
      "period_days is the trailing window length in days.",
      "api_equivalent_usd is the list-price equivalent of the machine's model traffic in that window."
    ],
    "fields": {
      "api_equivalent_usd": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      },
      "as_of": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "period_days": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "total_tokens": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "vm_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "MachineUsageResult": {
    "additional_properties": false,
    "constraints": [
      "usage is null when the daemon has no readout (not a Cloud VM, endpoint unavailable, or usage not ready)."
    ],
    "fields": {
      "usage": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "MachineUsage"
        }
      }
    },
    "kind": "object"
  },
  "MintTerminalRendererResult": {
    "additional_properties": false,
    "fields": {
      "endpoint": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "incarnation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "protocol_version": {
        "nullable": false,
        "presence": "required",
        "since": 11,
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "rights": {
        "constraints": [
          {
            "current_value": 7
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "supports_viewer_size_priority": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "token": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "ttl_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "MoveTerminalResult": {
    "additional_properties": false,
    "fields": {
      "changed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "lifecycle": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalLifecycle"
        }
      },
      "pane": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "pane_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "replayed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "screen": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "workspace": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "NameSource": {
    "kind": "enum",
    "values": [
      "user",
      "auto"
    ]
  },
  "NewRowResult": {
    "additional_properties": false,
    "fields": {
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "pane_id": {
        "capability": "row-client-keys-v1",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "screen_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_id": {
        "capability": "row-client-keys-v1",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "transaction": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "NoteSizeActivityResult": {
    "additional_properties": false,
    "fields": {
      "changed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "NotificationLevel": {
    "kind": "enum",
    "values": [
      "info",
      "warning",
      "error"
    ]
  },
  "NotificationMarker": {
    "additional_properties": false,
    "fields": {
      "level": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "NotificationLevel"
        }
      },
      "notification": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "source": {
        "capability": "notification-source-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "NotificationSource"
        }
      },
      "unread": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "NotificationSource": {
    "kind": "enum",
    "values": [
      "cli",
      "terminal",
      "agent",
      "daemon"
    ]
  },
  "NotifyResult": {
    "additional_properties": false,
    "fields": {
      "notification": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "Pane": {
    "kind": "untagged_union",
    "variants": [
      {
        "kind": "ref",
        "name": "LivePane"
      },
      {
        "kind": "ref",
        "name": "DeadPane"
      }
    ]
  },
  "PaneDirection": {
    "kind": "enum",
    "values": [
      "left",
      "right",
      "up",
      "down"
    ]
  },
  "PaneKind": {
    "kind": "enum",
    "values": [
      "pty",
      "browser"
    ]
  },
  "PaneNeighborResult": {
    "additional_properties": false,
    "fields": {
      "pane": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "PaneRef": {
    "kind": "opaque_json",
    "reason": "A pane named by its numeric id or its public pane_ id."
  },
  "PaneSurfaceResult": {
    "additional_properties": false,
    "fields": {
      "pane_id": {
        "capability": "split-client-keys-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "replayed": {
        "capability": "split-client-keys-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "screen_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_id": {
        "capability": "split-client-keys-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": true,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "PhoneLinkOfferResult": {
    "additional_properties": false,
    "fields": {
      "offered": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "PingResult": {
    "additional_properties": false,
    "fields": {
      "build_commit": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "ghostty_commit": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "ok": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": true
        }
      },
      "protocol": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "version": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ProcessInfoResult": {
    "additional_properties": false,
    "fields": {
      "command": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "cwd": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "foreground_cwd": {
        "description": "Working directory of the process group that owns the PTY, read at request time. Null when the lookup fails; absent from daemons that predate the field. Clients treat absence as null.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "foreground_executable": {
        "description": "Executable path or name of the PTY foreground process-group leader, read at request time. Null when the lookup fails; absent from daemons that predate the field. Clients treat absence as null.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pid": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "ProgramResumeRecord": {
    "additional_properties": false,
    "fields": {
      "accepted_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "argv": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "cwd": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "cwd_from_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "exited_at_ms": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "owner_pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ProgramResumeRecordsResult": {
    "additional_properties": false,
    "fields": {
      "records": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ProgramResumeRecord"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ProgramStatusState": {
    "kind": "enum",
    "values": [
      "working",
      "blocked",
      "error",
      "done"
    ]
  },
  "ProviderWorkspaceMutationResult": {
    "additional_properties": false,
    "fields": {
      "key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ReadScreenResult": {
    "additional_properties": false,
    "fields": {
      "text": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ReadScrollbackResult": {
    "additional_properties": false,
    "fields": {
      "epoch": {
        "nullable": false,
        "presence": "required",
        "since": 10,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderRow"
          },
          "kind": "array"
        }
      },
      "start": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "total": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "ReattachViewResult": {
    "additional_properties": false,
    "fields": {
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "SizeState"
        }
      }
    },
    "kind": "object"
  },
  "ReleaseWorkspaceNamesResult": {
    "additional_properties": false,
    "fields": {
      "released": {
        "description": "Workspace names this call handed back to the automatic namer.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "still_pinned": {
        "description": "User-owned names left pinned: a row renamed between the read and its release.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "RemoteHostAppPermissions": {
    "additional_properties": false,
    "fields": {
      "accessibility": {
        "constraints": [
          "AXIsProcessTrusted() in the cmux app."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "screen_recording": {
        "constraints": [
          "CGPreflightScreenCaptureAccess() in the cmux app."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "RemoteHostAppResult": {
    "additional_properties": false,
    "fields": {
      "host_pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "secret": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "socket": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "RenderCursor": {
    "additional_properties": false,
    "fields": {
      "blink": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "color": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "style": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "CursorStyle"
        }
      },
      "visible": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "x": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "y": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "RenderGraphicFormat": {
    "kind": "enum",
    "values": [
      "rgb",
      "rgba"
    ]
  },
  "RenderGraphicImage": {
    "additional_properties": false,
    "fields": {
      "data": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "format": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "RenderGraphicFormat"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "height": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "RenderGraphicPlacement": {
    "additional_properties": false,
    "fields": {
      "anchor_col": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "anchor_row": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "columns": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "grid_cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "grid_rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "image_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "ordinal": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "pixel_height": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "pixel_width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "placement_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "source_height": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "source_width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "source_x": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "source_y": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "viewport_col": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int32"
        }
      },
      "viewport_row": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int32"
        }
      },
      "viewport_visible": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "x_offset": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "y_offset": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "z": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int32"
        }
      }
    },
    "kind": "object"
  },
  "RenderGraphics": {
    "additional_properties": false,
    "fields": {
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "images": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderGraphicImage"
          },
          "kind": "array"
        }
      },
      "placements": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderGraphicPlacement"
          },
          "kind": "array"
        }
      },
      "removed_image_ids": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "uint32"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "RenderGraphicsDelta": {
    "additional_properties": false,
    "fields": {
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "images": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderGraphicImage"
          },
          "kind": "array"
        }
      },
      "placements": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderGraphicPlacement"
          },
          "kind": "array"
        }
      },
      "removed_image_ids": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "uint32"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "RenderRow": {
    "additional_properties": false,
    "fields": {
      "row": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "runs": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderRun"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "RenderRun": {
    "additional_properties": false,
    "fields": {
      "attrs": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "bg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "fg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "text": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "underline": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "RenderUnderline"
        }
      },
      "width_hint": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "RenderUnderline": {
    "kind": "enum",
    "values": [
      "single",
      "double",
      "curly",
      "dotted",
      "dashed"
    ]
  },
  "ReportAgentResult": {
    "additional_properties": false,
    "fields": {
      "session": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "source": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "AgentReportSource"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "AgentState"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "ResizeSurfaceResult": {
    "additional_properties": false,
    "fields": {
      "accepted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "reservation_id": {
        "nullable": true,
        "presence": "required",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ResolveTerminalResult": {
    "additional_properties": false,
    "fields": {
      "exit": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalExit"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "launch_spec": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "lifecycle": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalLifecycle"
        }
      },
      "pane_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "screen_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "tabs": {
        "capability": "terminal-by-tab-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "workspace_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ResourceSelectors": {
    "additional_properties": false,
    "fields": {
      "agent": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "browser": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "client": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "frontend_projection": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "machine": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "notification": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pairing_request": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pane": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "screen": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "session": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "sidebar_view": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "split": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "stream": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "tab": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "RowHeight": {
    "additional_properties": false,
    "fields": {
      "height": {
        "constraints": [
          {
            "maximum": 1000,
            "minimum": 100
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "row": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "RowMarkerPoint": {
    "additional_properties": false,
    "constraints": [
      "row_marker is a host row marker of the primary screen (terminal-history page markers)."
    ],
    "fields": {
      "col": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "row_marker": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "RunResult": {
    "additional_properties": false,
    "fields": {
      "already_exited": {
        "nullable": false,
        "presence": "required",
        "since": 11,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "exit": {
        "nullable": true,
        "presence": "required",
        "since": 11,
        "type": {
          "kind": "ref",
          "name": "TerminalExit"
        }
      },
      "lifecycle": {
        "nullable": false,
        "presence": "required",
        "since": 11,
        "type": {
          "kind": "ref",
          "name": "TerminalLifecycle"
        }
      },
      "pane": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "pane_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "screen": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "required",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "since": 11,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "workspace": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SavedTabGroupMember": {
    "additional_properties": true,
    "fields": {
      "cwd": {
        "description": "kind terminal.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "engine": {
        "description": "kind browser. Known values: webkit, cef.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "kind": {
        "description": "Known values: terminal (terminal_id, cwd, title) and browser (url, engine, profile_id, title). A member of another kind keeps its fields in the additional properties.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "profile_id": {
        "description": "kind browser.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "description": "kind terminal.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "description": "kind browser.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SavedTabGroupRecord": {
    "additional_properties": true,
    "fields": {
      "color": {
        "description": "Known values: grey, blue, red, yellow, green, pink, purple, cyan, orange, or a custom #RRGGBB. Other values are future colors.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "members": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "SavedTabGroupMember"
          },
          "kind": "array"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "room": {
        "description": "The room whose bar shows the saved group (`default` for groups saved by these commands).",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "updated_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "Screen": {
    "additional_properties": false,
    "fields": {
      "active": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "active_pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "color": {
        "description": "The screen color.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "columns": {
        "description": "The screen's layout columns.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "LayoutColumnNode"
          },
          "kind": "array"
        }
      },
      "floating": {
        "description": "floating-panes-v1: panes above the tiled layout, back to front.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "FloatingPane"
          },
          "kind": "array"
        }
      },
      "group": {
        "description": "The screen group the screen is in.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "hidden_dividers": {
        "description": "split-divider-visibility-v1: splits whose divider is hidden.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "icon": {
        "description": "The screen icon.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "layout": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Layout"
        }
      },
      "layout_revision": {
        "capability": "layout-revision-fence-v1",
        "description": "Monotonic layout revision incremented on structural or ratio changes to this screen.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "panes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Pane"
          },
          "kind": "array"
        }
      },
      "pinned": {
        "description": "The screen is pinned.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "quick_terminal": {
        "description": "quick-terminal-v1: the screen's quick terminal.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "resource_id": {
        "description": "The screen's public id.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "short_id": {
        "constraints": [
          {
            "pattern": "^[a-z0-9]{6}$"
          }
        ],
        "nullable": false,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "viewport_base_width": {
        "description": "The viewport width the split widths are relative to.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      },
      "viewport_splits": {
        "description": "Viewport widths of splits.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "ViewportSplitWidth"
          },
          "kind": "array"
        }
      },
      "zoomed_pane": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "ScreenGroupRun": {
    "additional_properties": false,
    "fields": {
      "collapsed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "color": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "count": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "icon": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "saved_id": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "screens": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "start": {
        "description": "The index of the run's first screen.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "SelectionPane": {
    "additional_properties": false,
    "fields": {
      "active_tab": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "focused_at": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "SelectionScreen": {
    "additional_properties": false,
    "fields": {
      "active": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "active_pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "panes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "SelectionPane"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "SendExpectAgent": {
    "additional_properties": false,
    "fields": {
      "session": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsCommandConnections": {
    "additional_properties": false,
    "constraints": [
      "accepted counts the connections that registered, under the kind each has now.",
      "refused counts the connections dropped at the connection limit, under the kind known at that moment (terminal, local, websocket or remote)."
    ],
    "fields": {
      "accepted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "refused": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsCommandRow": {
    "additional_properties": false,
    "constraints": [
      "name is a legacy command name, a protocol 2 method name or other (a line that is neither, a command word the daemon does not know, an app-private frame); never a word of a request.",
      "kind is one of the daemon's own words: unknown, local, terminal, hook, plugin, app, tui, cli, mcp, remote-probe, remote-link, remote, websocket, other. A kind that set-client-info declared outside that list counts as other.",
      "total_ns and max_ns are the handler's time from the decoded line to its reply queued for the connection's writer; the wait in the connection's queue is not counted.",
      "hist has 16 counts: the requests below hist_bounds_ns[0], then one bucket for each bound, then the requests at or above the last bound."
    ],
    "fields": {
      "count": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hist": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "uint64"
          },
          "kind": "array"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "max_ns": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "total_ns": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsCommands": {
    "additional_properties": false,
    "constraints": [
      "Counts every request the daemon handled since it started, by command name and by client kind; always on.",
      "names counts the command names that have rows of their own; past name_limit the requests of a further name count in the row named other.",
      "hist_bounds_ns holds the upper bounds, in nanoseconds, of the first 15 buckets of each hist: 250000 (0.25 ms), then each twice the one before, up to 4096000000; the last bucket has no upper bound.",
      "rows has one entry for each name and kind with a request, the largest total_ns first.",
      "connections has one entry for each client kind with a connection."
    ],
    "fields": {
      "connections": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsCommandConnections"
          },
          "kind": "array"
        }
      },
      "hist_bounds_ns": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "uint64"
          },
          "kind": "array"
        }
      },
      "name_limit": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "names": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsCommandRow"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsConnections": {
    "additional_properties": false,
    "constraints": [
      "refused counts sockets dropped at limit; for hook producers each one is a lost event."
    ],
    "fields": {
      "accepted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "active": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "limit": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "peak": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "refused": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDisk": {
    "additional_properties": false,
    "constraints": [
      "registry_bytes, wal_bytes and shm_bytes are the sizes of the registry file and its -wal and -shm files.",
      "files lists at most 32 entries of the registry's directory, largest first; files_unlisted counts the others, and files_truncated is true when the listing stopped at 20000 entries.",
      "journal and segments are null when the registry could not be read, and error says why; so is checkpoints when present.",
      "checkpoints is present only when the request's include also names disk_checkpoints; older daemons never send it.",
      "Reads on its own read-only connection, never under the registry lock and never a scan of the live journal."
    ],
    "fields": {
      "checkpoints": {
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "ServerStatsDiskCheckpoints"
        }
      },
      "error": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "files": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsDiskFile"
          },
          "kind": "array"
        }
      },
      "files_truncated": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "files_unlisted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "freelist_pages": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "journal": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsDiskJournal"
        }
      },
      "page_count": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "page_size": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "registry_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "segments": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsDiskSegments"
        }
      },
      "shm_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "wal_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDiskCheckpoints": {
    "additional_properties": false,
    "constraints": [
      "checkpoints counts the rows of the registry's journal_checkpoints table; bytes sums each row's id, state and content references plus 96 bytes, and largest_bytes is the largest row.",
      "budget_bytes is the daemon's checkpoint disk budget: the newest 16 checkpoints that pruning keeps plus 8 not yet sealed, 2 MiB each; over_budget is true when bytes exceeds it."
    ],
    "fields": {
      "budget_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "checkpoints": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "largest_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "over_budget": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDiskFile": {
    "additional_properties": false,
    "constraints": [
      "name is an entry of the registry's directory; a directory's bytes and files count every file under it, and a file counts 1."
    ],
    "fields": {
      "bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "files": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDiskJournal": {
    "additional_properties": false,
    "constraints": [
      "The live journal holds the rows not sealed yet; live_rows counts first_sequence through head_sequence.",
      "The per-kind numbers come from the newest 1024 rows, not a scan; estimated_live_bytes is live_rows times their mean size.",
      "kinds lists at most 16 kinds of the sample, by bytes."
    ],
    "fields": {
      "estimated_live_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "first_sequence": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "head_sequence": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kinds": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsDiskJournalKind"
          },
          "kind": "array"
        }
      },
      "live_rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "sample_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "sample_rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "sample_span_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDiskJournalKind": {
    "additional_properties": false,
    "constraints": [
      "sample_bytes counts the kind's rows among the newest journal rows: every text and blob column plus 64 bytes a row.",
      "bytes_per_day is the rate those rows were written at, null when the sample spans under a second.",
      "budget_bytes_per_day is the kind's entry in the daemon's disk budget table; over_budget is true when bytes_per_day is above it."
    ],
    "fields": {
      "budget_bytes_per_day": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "bytes_per_day": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "over_budget": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "sample_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "sample_rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDiskSegmentCodec": {
    "additional_properties": false,
    "constraints": [],
    "fields": {
      "codec": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "compressed_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "records": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "segments": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "uncompressed_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDiskSegmentKind": {
    "additional_properties": false,
    "constraints": [
      "segments counts the sealed segments that hold at least one record of kind."
    ],
    "fields": {
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "segments": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsDiskSegments": {
    "additional_properties": false,
    "constraints": [
      "Sealed journal segments by codec; kinds lists at most 16 kinds by the number of segments that hold them."
    ],
    "fields": {
      "by_codec": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsDiskSegmentCodec"
          },
          "kind": "array"
        }
      },
      "compressed_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kinds": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsDiskSegmentKind"
          },
          "kind": "array"
        }
      },
      "records": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "segments": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "uncompressed_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsHistogram": {
    "additional_properties": false,
    "constraints": [
      "Percentiles are log-linear bucket upper bounds and overestimate the true sample by at most 25%.",
      "Latency histograms are in microseconds; batch_size counts events."
    ],
    "fields": {
      "count": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "max": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "mean": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "p50": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "p90": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "p99": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsHookQueue": {
    "additional_properties": false,
    "constraints": [
      "queued_events counts the hook event lines in this session's queues (hook-spool/ beside the socket): events no daemon answered yet, and answered ones a sender has not removed yet.",
      "reset_dropped_events counts hook events that cmux session NAME reset-state dropped with a session's saved state, for every session whose socket shares this one's directory.",
      "undeliverable_events counts hook events a live daemon took several times in a row and never answered (it closed on them, or did not reply within its own longest journal wait), so their senders gave them up, for every session whose socket shares this one's directory."
    ],
    "fields": {
      "queued_events": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "reset_dropped_events": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "undeliverable_events": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsJournalFollower": {
    "additional_properties": false,
    "constraints": [
      "kinds is the stream's kind filter as sent (a trailing .* is a prefix); empty means every kind.",
      "max_sensitivity is public, metadata or sensitive; null means no limit. A remote client's limit is metadata.",
      "left_ms is null while the stream is live; otherwise the stream ended that long ago and still keeps rows until grace_ms is over.",
      "keeps_hook_rows: the stream is sent agent.state.changed rows at sensitive, so every agent hook report is a journal row.",
      "keeps_report_rows: the stream is sent agent.report rows at sensitive, so every agent plugin report is a journal row."
    ],
    "fields": {
      "client": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "connected_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "keeps_hook_rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "keeps_report_rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "kinds": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "left_ms": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "max_sensitivity": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "remote": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "stream_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsJournalFollowers": {
    "additional_properties": false,
    "constraints": [
      "followers lists the live session.journal.subscribe streams with follow not false, and those that ended less than grace_ms ago.",
      "keep_all_ms is what is left of the time after the daemon became ready in which every report is a row; 0 when it is over.",
      "journal_hook_keeps_rows: an enabled journal hook's kind filter matches a row the daemon leaves out at rest; null when the daemon has not read its hooks since it started or since they changed (the next report reads them).",
      "hook_rows_kept and report_rows_kept say whether a report that changes no durable state is appended now."
    ],
    "fields": {
      "followers": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsJournalFollower"
          },
          "kind": "array"
        }
      },
      "grace_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hook_rows_kept": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "journal_hook_keeps_rows": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "keep_all_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "report_rows_kept": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsJournalWriter": {
    "additional_properties": false,
    "constraints": [
      "commit_us excludes lock wait; commit_lock_wait_us is the writer waiting for the registry lock.",
      "terminal_queued and durable_queued are live lane depths."
    ],
    "fields": {
      "batch_size": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "batches": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "commit_failures": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "commit_lock_wait_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "commit_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "deadline_expiries": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "durable_events": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "durable_queued": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "phase": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsWriterPhase"
        }
      },
      "phase_for_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "receipt_wait_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "terminal_events": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "terminal_queued": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsLockDetail": {
    "additional_properties": false,
    "constraints": [
      "contended_acquisitions counts waits of at least 1 ms; stalls counts waits of at least 100 ms.",
      "sites counts the distinct acquiring source locations since daemon start.",
      "by_hold_total is ordered by hold_total_us descending and by_hold_p99 by hold_p99_us descending; each holds at most twenty entries."
    ],
    "fields": {
      "by_hold_p99": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsLockSiteDetail"
          },
          "kind": "array"
        }
      },
      "by_hold_total": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsLockSiteDetail"
          },
          "kind": "array"
        }
      },
      "contended_acquisitions": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hold_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "holder": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsLockHolder"
        }
      },
      "last_stall": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsLockStall"
        }
      },
      "sites": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "stalls": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "wait_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsLockHolder": {
    "additional_properties": false,
    "constraints": [
      "site is the file:line that acquired the registry lock."
    ],
    "fields": {
      "held_for_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "site": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsLockSite": {
    "additional_properties": false,
    "constraints": [],
    "fields": {
      "acquisitions": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hold_max_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hold_total_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "site": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsLockSiteDetail": {
    "additional_properties": false,
    "constraints": [
      "hold_p99_us and wait_p99_us are power-of-two bucket bounds: at most twice the true value and never above the matching maximum."
    ],
    "fields": {
      "acquisitions": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hold_max_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hold_p99_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hold_total_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "site": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "wait_max_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "wait_p99_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "wait_total_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsLockStall": {
    "additional_properties": false,
    "constraints": [
      "blocker is the site holding the lock when the waiter's wait began, or null when it was free."
    ],
    "fields": {
      "blocker": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "waited_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "waiter": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsLocks": {
    "additional_properties": false,
    "constraints": [
      "registry is the workspace registry lock and state the mux state lock; sites are the source locations that acquired them."
    ],
    "fields": {
      "registry": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsLockDetail"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsLockDetail"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsRegistryLock": {
    "additional_properties": false,
    "constraints": [
      "contended_acquisitions counts waits of at least 1 ms; stalls counts waits of at least 100 ms.",
      "top_sites is ordered by hold_total_us descending and holds at most eight entries."
    ],
    "fields": {
      "contended_acquisitions": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "hold_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "holder": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsLockHolder"
        }
      },
      "last_stall": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsLockStall"
        }
      },
      "stalls": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "top_sites": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "ServerStatsLockSite"
          },
          "kind": "array"
        }
      },
      "wait_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsResourceProjection": {
    "additional_properties": false,
    "constraints": [
      "read_us, index_us and diff_us split each topology projection: stored topology read, live resource index rebuild, and the live-tree diff.",
      "commit_us is the whole registry commit of a projected patch (only the commit that follows a projection counts); commit_prune_us, commit_apply_us and commit_journal_us are its unchanged-row pruning, row writes and journal append.",
      "projected_changes, written_changes and journaled_changes count durable patch changes, changes left after pruning, and public journal changes.",
      "full_projections plus scoped_projections is projections; a scoped projection restates only the workspaces it changed, and scope_fallbacks counts scoped projections that found a change outside their scope and ran full. crosschecks counts scoped projections compared with the full projection (debug builds, or CMUX_TUI_PROJECTION_CROSSCHECK=1); crosscheck_mismatches counts comparisons that differed."
    ],
    "fields": {
      "commit_apply_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "commit_journal_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "commit_prune_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "commit_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "commits": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "crosscheck_mismatches": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "crosschecks": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "diff_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "full_projections": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "index_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "journaled_changes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "projected_changes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "projections": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "read_us": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      },
      "scope_fallbacks": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "scoped_projections": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "written_changes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHistogram"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsResult": {
    "additional_properties": false,
    "constraints": [
      "schema is 1.",
      "journal_writer is null for ephemeral sessions without a durable journal.",
      "Counters accumulate since daemon start; reading them never touches SQLite or the journal, except the disk section.",
      "resource_projection is present only when the request names it in include.",
      "write_path is present only when the request names it in include.",
      "locks is present only when the request names it in include.",
      "hook_queue is present only when the request names it in include and the session serves a socket.",
      "disk is present only when the request names it in include and the session keeps its registry on disk.",
      "disk.checkpoints is present only when the request names both disk and disk_checkpoints in include.",
      "commands is present only when the request names it in include.",
      "journal_followers is present only when the request names it in include."
    ],
    "fields": {
      "commands": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ServerStatsCommands"
        }
      },
      "connections": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsConnections"
        }
      },
      "disk": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ServerStatsDisk"
        }
      },
      "hook_queue": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ServerStatsHookQueue"
        }
      },
      "journal_followers": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ServerStatsJournalFollowers"
        }
      },
      "journal_writer": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsJournalWriter"
        }
      },
      "locks": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ServerStatsLocks"
        }
      },
      "registry_lock": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ServerStatsRegistryLock"
        }
      },
      "resource_projection": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ServerStatsResourceProjection"
        }
      },
      "schema": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "uptime_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "write_path": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ServerStatsWritePath"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsWritePath": {
    "additional_properties": false,
    "constraints": [
      "Counters accumulate since daemon start.",
      "writer_registry_locks counts process-wide and is zero unless the journal writer took the workspace registry lock, a lock-order defect.",
      "wal_commits counts registry commits written to the WAL and wal_synced_commits those the WAL syncer flushed to disk; registry_wal_frame_bytes counts the bytes of the WAL frames those commits appended (a 24-byte header and one page each); registry_wal_file_bytes is the registry's WAL file size now and registry_wal_file_high_water_bytes the largest size seen since daemon start. Each is absent from daemons older than its field."
    ],
    "fields": {
      "effect_intent_batches": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "effect_intent_failures": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "effect_intents": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "registry_wal_file_bytes": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "registry_wal_file_high_water_bytes": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "registry_wal_frame_bytes": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "request_effect_commits": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "wal_commits": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "wal_synced_commits": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "writer_registry_locks": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ServerStatsWriterPhase": {
    "kind": "enum",
    "values": [
      "idle",
      "waiting_lock",
      "committing"
    ]
  },
  "SetCellPixelsResult": {
    "additional_properties": false,
    "fields": {
      "failures": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "CellPixelFailure"
          },
          "kind": "array"
        }
      },
      "resizes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "CellPixelResize"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "SetClientInfoResult": {
    "additional_properties": false,
    "fields": {
      "api_revision": {
        "constraints": [
          "The numbered revision behind api_version. Only when the request sent api_version."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "api_version": {
        "constraints": [
          "The dated API version that serves this connection (YYYY-MM-DD). Only when the request sent api_version."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SetHostSizePolicyResult": {
    "additional_properties": false,
    "fields": {
      "policy": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "HostSizePolicy"
        }
      }
    },
    "kind": "object"
  },
  "SetSizeCountsResult": {
    "additional_properties": false,
    "fields": {
      "changed": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "outcome": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ViewAttachmentOutcome"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SetSizePolicyResult": {
    "additional_properties": false,
    "fields": {
      "state": {
        "constraints": [
          "Present for a surface policy."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "SizeState"
        }
      }
    },
    "kind": "object"
  },
  "SetTerminalIdlePolicyResult": {
    "additional_properties": false,
    "fields": {
      "idle_close_seconds": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SetTerminalKeepResult": {
    "additional_properties": false,
    "fields": {
      "keep": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "remote-terminal-tabs-v1",
        "default": null,
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SetTerminalTailPinResult": {
    "additional_properties": false,
    "fields": {
      "pinned": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "terminal": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "ShownProgramStatus": {
    "additional_properties": false,
    "fields": {
      "progress": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ProgramStatusState"
        }
      }
    },
    "kind": "object"
  },
  "ShutdownDaemonResult": {
    "additional_properties": false,
    "fields": {
      "accepted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": true
        }
      },
      "ended_terminals": {
        "capability": "terminal-reap-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "SidebarPluginResult": {
    "additional_properties": false,
    "fields": {
      "error": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "retry_after_ms": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "surface": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "Size": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "constraints": [
          {
            "maximum": 10000,
            "minimum": 1
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "rows": {
        "constraints": [
          {
            "maximum": 10000,
            "minimum": 1
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "SizeDetachActor": {
    "additional_properties": false,
    "fields": {
      "device_name": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "display_name": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "user_id": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SizeDeviceKind": {
    "fallback": "unknown",
    "kind": "enum",
    "values": [
      "mac",
      "iphone",
      "ipad",
      "tui",
      "browser",
      "linux",
      "windows",
      "unknown"
    ]
  },
  "SizeMode": {
    "kind": "enum",
    "values": [
      "latest",
      "smallest",
      "largest",
      "priority",
      "fixed"
    ]
  },
  "SizeParticipant": {
    "additional_properties": false,
    "fields": {
      "counts": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "counts_override": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "device_id": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "device_kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "SizeDeviceKind"
        }
      },
      "device_name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "display_name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "priority_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "user_id": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "via": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "viewport": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Size"
        }
      }
    },
    "kind": "object"
  },
  "SizePolicy": {
    "additional_properties": false,
    "fields": {
      "fixed": {
        "constraints": [
          "Grid used by mode fixed; clamped to at least 2 x 1."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Size"
        }
      },
      "mode": {
        "default": "latest",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "SizeMode"
        }
      },
      "priority": {
        "constraints": [
          "Priority keys `<user_id or anon:id>/<device_kind>`, highest first."
        ],
        "default": [],
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "SizeReason": {
    "kind": "enum",
    "values": [
      "latest",
      "smallest",
      "largest",
      "priority",
      "fixed",
      "held",
      "priority-fallback"
    ]
  },
  "SizeState": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "owners": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "participants": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "SizeParticipant"
          },
          "kind": "array"
        }
      },
      "policy": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "SizePolicy"
        }
      },
      "reason": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "SizeReason"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "SizingIdentity": {
    "additional_properties": false,
    "fields": {
      "device_id": {
        "constraints": [
          "Stable per-install device id; tells two devices of one user apart."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "device_kind": {
        "constraints": [
          "mac, iphone, ipad, tui, browser, linux, windows; anything else is unknown."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "device_name": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "display_name": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "user_id": {
        "constraints": [
          "Asserted by the client; the daemon does not verify it."
        ],
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SnapshotRequestHave": {
    "additional_properties": false,
    "constraints": [
      "The snapshot state the viewer holds; a snapshot_version other than the host's is unsupported_version."
    ],
    "fields": {
      "generation": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "offset": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "snapshot_version": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "SnapshotRequestResult": {
    "additional_properties": false,
    "constraints": [
      "accepted: the viewer's next attach event is a READY snapshot. collapsed: a snapshot is already pending and answers this request. snapshot_throttled: the viewer got a snapshot less than 500 ms ago; retry after retry_after_ms. Every status echoes request_id."
    ],
    "fields": {
      "reason": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "request_id": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "retry_after_ms": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "status": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "accepted",
            "collapsed",
            "snapshot_throttled"
          ]
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "SplitDirection": {
    "kind": "enum",
    "values": [
      "right",
      "down"
    ]
  },
  "SplitRespawn": {
    "additional_properties": false,
    "fields": {
      "cwd": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "engine": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "env": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "map",
          "values": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "profile_id": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "shell_args": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "terminal_id": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "SplitSizingPolicy": {
    "kind": "enum",
    "values": [
      "even",
      "halve"
    ]
  },
  "SurfaceResult": {
    "additional_properties": false,
    "fields": {
      "pane_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "screen_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": true,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "transaction": {
        "capability": "tab-create-place-v1",
        "description": "The transaction of a new-tab request, when it sent one.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "Tab": {
    "additional_properties": false,
    "fields": {
      "app": {
        "description": "app-screens-v1: the app (and route) an app tab shows.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "attention": {
        "description": "tab-attention-v1: an agent needs the person in this tab.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "TabAttention"
        }
      },
      "browser_engine": {
        "description": "A frontend browser's engine.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "browser_error": {
        "nullable": true,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "browser_frames_stalled": {
        "nullable": true,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "browser_owner": {
        "description": "The frontend that owns the browser.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "browser_profile_id": {
        "description": "A frontend browser's profile.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "browser_renderer": {
        "description": "Who renders a browser tab.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "enum",
          "values": [
            "daemon",
            "frontend"
          ]
        }
      },
      "browser_source": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "external",
            "launched"
          ]
        }
      },
      "browser_status": {
        "nullable": true,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "enum",
          "values": [
            "starting",
            "live",
            "failed"
          ]
        }
      },
      "content_resource_id": {
        "description": "The public id of what the tab shows.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "description": "What a conversation tab shows.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "ConversationTabRecord"
        }
      },
      "cwd": {
        "description": "The terminal's working directory.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "dead": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "end": {
        "description": "terminal-state-v1: why a dead terminal ended.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "favicon_url": {
        "description": "A frontend browser's favicon.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "git_branch": {
        "description": "The git branch of cwd.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "git_detached": {
        "description": "cwd's checkout has a detached HEAD.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "group": {
        "description": "The tab group the tab is in.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "host_record_version": {
        "description": "The record version of a terminal its host has but cannot adopt.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "pty",
            "browser",
            "conversation",
            "remote-terminal"
          ]
        }
      },
      "name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "notification": {
        "nullable": true,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "ref",
          "name": "NotificationMarker"
        }
      },
      "pinned": {
        "description": "The tab is pinned.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "pinned_url": {
        "description": "A pinned browser tab's home URL.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "program_status": {
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "ShownProgramStatus"
        }
      },
      "relaunch": {
        "description": "How the tab relaunches after a restart.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "remote": {
        "description": "A remote terminal tab's record.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "short_id": {
        "constraints": [
          {
            "pattern": "^[a-z0-9]{6}$"
          }
        ],
        "nullable": false,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "size": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Size"
        }
      },
      "supports_clear_history_key_fallback": {
        "capability": "clear-history-key-v1",
        "nullable": false,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_resource_id": {
        "description": "The tab's public id.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_host_fallback": {
        "description": "Why a terminal will end with something other than its shell although terminal hosts are on: `breakaway_denied` (Windows: the host runs inside the daemon's kill-on-close Job Object and ends when that job closes) or `host_start_failed` (no host; the daemon runs the terminal and it ends with the daemon). Null otherwise and for browser tabs. A string, not an enum: clients read an unknown value as a notice for another reason.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": true,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "constraints": [
          {
            "pattern": "^term_[0-9a-f]{32}$"
          }
        ],
        "nullable": true,
        "presence": "optional",
        "since": 10,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_state": {
        "description": "running, reconnecting, failed or exited, for a terminal tab.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title_activity": {
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title_text": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "description": "A browser tab's URL.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TabAttention": {
    "additional_properties": false,
    "fields": {
      "at_ms": {
        "description": "When it was marked, in Unix milliseconds.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "reason": {
        "description": "Why the tab needs the person.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TabGroupEndedTerminal": {
    "additional_properties": true,
    "fields": {
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TabGroupOutcome": {
    "additional_properties": true,
    "fields": {
      "group": {
        "description": "Null when the command left no group.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TabGroupRecord"
        }
      },
      "pane": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "surfaces": {
        "description": "Members in strip order.",
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "workspace": {
        "description": "The workspace of the group's pane.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "TabGroupRecord": {
    "additional_properties": true,
    "fields": {
      "collapsed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "color": {
        "description": "Known values: grey, blue, red, yellow, green, pink, purple, cyan, orange, or a custom #RRGGBB. Other values are future colors.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name": {
        "description": "May be empty: the group shows only its color.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "saved_id": {
        "description": "The linked saved group.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TabGroupRun": {
    "additional_properties": true,
    "fields": {
      "collapsed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "color": {
        "description": "Known values: grey, blue, red, yellow, green, pink, purple, cyan, orange, or a custom #RRGGBB. Other values are future colors.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "count": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "icon": {
        "description": "tab-group-icon-v1: the group's icon string.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pane": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "saved_id": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "start": {
        "description": "Strip index of the first member.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "surfaces": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "TabPlace": {
    "additional_properties": false,
    "constraints": [
      "Exactly one of after, after_creation, before and start:true."
    ],
    "fields": {
      "after": {
        "default": null,
        "description": "Right after this tab of pane.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "after_creation": {
        "default": null,
        "description": "Right after the tab of an earlier create request of this connection for pane: the transaction of that request (1 to 128 printable ASCII). That tab does not have to be there yet.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "before": {
        "default": null,
        "description": "Right before this tab of pane.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "joins": {
        "default": null,
        "description": "true: the tab joins the tab group of the tab that after, after_creation or before names. Refused with start.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "start": {
        "default": null,
        "description": "true: the first tab after the pinned tabs.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TabRef": {
    "kind": "opaque_json",
    "reason": "A tab named by its numeric surface id or its public tab_ id."
  },
  "TerminalClipboardHost": {
    "additional_properties": false,
    "fields": {
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalClipboardHostKind"
        }
      },
      "name": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalClipboardHostKind": {
    "kind": "enum",
    "values": [
      "local",
      "remote",
      "cloud"
    ]
  },
  "TerminalClipboardLocation": {
    "kind": "enum",
    "values": [
      "standard",
      "selection",
      "primary"
    ]
  },
  "TerminalClipboardReplyResult": {
    "additional_properties": false,
    "fields": {
      "accepted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "granted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TerminalClipboardSubscribeResult": {
    "additional_properties": false,
    "fields": {
      "clipboard_read_ready": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TerminalColorOverrides": {
    "additional_properties": false,
    "fields": {
      "bg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "cursor": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "fg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      }
    },
    "kind": "object"
  },
  "TerminalColors": {
    "additional_properties": false,
    "fields": {
      "bg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "cursor": {
        "nullable": true,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "cursor_blink": {
        "nullable": true,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "cursor_style": {
        "nullable": true,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "ref",
          "name": "CursorStyle"
        }
      },
      "fg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "overrides": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "TerminalColorOverrides"
        }
      },
      "palette": {
        "constraints": [
          "Decimal string keys are palette indexes 0 through 255."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "map",
          "values": {
            "kind": "ref",
            "name": "ColorHex"
          }
        }
      },
      "selection_bg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "selection_fg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      }
    },
    "kind": "object"
  },
  "TerminalCommandContext": {
    "additional_properties": false,
    "fields": {
      "command": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "cwd": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "exit_code": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int32"
        }
      },
      "output": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "text": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "truncated": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TerminalCommandContextIntent": {
    "kind": "enum",
    "values": [
      "context",
      "fix"
    ]
  },
  "TerminalCommandContextResult": {
    "additional_properties": false,
    "fields": {
      "context": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalCommandContext"
        }
      }
    },
    "kind": "object"
  },
  "TerminalCommandDeleteResult": {
    "additional_properties": false,
    "fields": {
      "deleted": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "TerminalCommandHistoryResult": {
    "additional_properties": false,
    "fields": {
      "enabled": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "retention_days": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "TerminalCommandList": {
    "additional_properties": false,
    "fields": {
      "commands": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "TerminalCommandRecord"
          },
          "kind": "array"
        }
      },
      "deletions": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "retention_days": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "truncated": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TerminalCommandRecord": {
    "additional_properties": false,
    "fields": {
      "command": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "cwd": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "duration_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "exit_code": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int32"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "started_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalEventsResult": {
    "additional_properties": false,
    "fields": {
      "events": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "TerminalRegistryEvent"
          },
          "kind": "array"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "TerminalExit": {
    "additional_properties": false,
    "fields": {
      "exited_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "outcome": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalExitOutcome"
        }
      }
    },
    "kind": "object"
  },
  "TerminalExitOutcome": {
    "kind": "tagged_union",
    "tag": "kind",
    "variants": {
      "exit": {
        "additional_properties": false,
        "fields": {
          "code": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "int32"
            }
          },
          "kind": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "exit"
            }
          }
        },
        "kind": "object"
      },
      "signal": {
        "additional_properties": false,
        "fields": {
          "core_dumped": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "boolean"
            }
          },
          "kind": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "signal"
            }
          },
          "signal": {
            "constraints": [
              {
                "minimum": 1
              }
            ],
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "int32"
            }
          }
        },
        "kind": "object"
      },
      "unknown": {
        "additional_properties": false,
        "fields": {
          "kind": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "unknown"
            }
          },
          "reason": {
            "constraints": [
              {
                "min_length": 1
              }
            ],
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "kind": "object"
      }
    }
  },
  "TerminalHistoryPage": {
    "additional_properties": false,
    "constraints": [
      "data is one base64 GHOSTSNP PAGE record (header, payload, CRC32C); marker is the page's first row."
    ],
    "fields": {
      "data": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "marker": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "TerminalHistoryPagesResult": {
    "additional_properties": false,
    "constraints": [
      "Pages are newest first; pass next_before as before for older pages until done."
    ],
    "fields": {
      "done": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "marker_epoch": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "next_before": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pages": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "TerminalHistoryPage"
          },
          "kind": "array"
        }
      },
      "snapshot_version": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "TerminalKey": {
    "kind": "enum",
    "values": [
      "unidentified",
      "backquote",
      "backslash",
      "bracket-left",
      "bracket-right",
      "comma",
      "digit0",
      "digit1",
      "digit2",
      "digit3",
      "digit4",
      "digit5",
      "digit6",
      "digit7",
      "digit8",
      "digit9",
      "equal",
      "a",
      "b",
      "c",
      "d",
      "e",
      "f",
      "g",
      "h",
      "i",
      "j",
      "k",
      "l",
      "m",
      "n",
      "o",
      "p",
      "q",
      "r",
      "s",
      "t",
      "u",
      "v",
      "w",
      "x",
      "y",
      "z",
      "minus",
      "period",
      "quote",
      "semicolon",
      "slash",
      "backspace",
      "enter",
      "space",
      "tab",
      "delete",
      "end",
      "home",
      "insert",
      "page-down",
      "page-up",
      "arrow-down",
      "arrow-left",
      "arrow-right",
      "arrow-up",
      "numpad0",
      "numpad1",
      "numpad2",
      "numpad3",
      "numpad4",
      "numpad5",
      "numpad6",
      "numpad7",
      "numpad8",
      "numpad9",
      "numpad-add",
      "numpad-backspace",
      "numpad-comma",
      "numpad-decimal",
      "numpad-divide",
      "numpad-enter",
      "numpad-equal",
      "numpad-multiply",
      "numpad-subtract",
      "numpad-up",
      "numpad-down",
      "numpad-right",
      "numpad-left",
      "numpad-begin",
      "numpad-home",
      "numpad-end",
      "numpad-insert",
      "numpad-delete",
      "numpad-page-up",
      "numpad-page-down",
      "escape",
      "f1",
      "f2",
      "f3",
      "f4",
      "f5",
      "f6",
      "f7",
      "f8",
      "f9",
      "f10",
      "f11",
      "f12",
      "f13",
      "f14",
      "f15",
      "f16",
      "f17",
      "f18",
      "f19",
      "f20"
    ]
  },
  "TerminalKeyAction": {
    "kind": "enum",
    "values": [
      "press",
      "release",
      "repeat"
    ]
  },
  "TerminalKeyInput": {
    "additional_properties": false,
    "constraints": [
      "consumed_mods must be a subset of mods.",
      "unshifted_codepoint, shifted_codepoint, and base_layout_codepoint contain exactly one Unicode scalar when present.",
      "utf8 contains no control characters.",
      "macos_option_as_alt may be false only when Alt is active and consumed."
    ],
    "fields": {
      "action": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "TerminalKeyAction"
        }
      },
      "base_layout_codepoint": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "composing": {
        "default": false,
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "consumed_mods": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalModifiers"
        }
      },
      "key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalKey"
        }
      },
      "macos_option_as_alt": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "mods": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalModifiers"
        }
      },
      "shifted_codepoint": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "unshifted_codepoint": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "utf8": {
        "constraints": [
          {
            "max_length": 4096
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalLastCommand": {
    "additional_properties": false,
    "fields": {
      "command": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "ended_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "exit_code": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "int32"
        }
      },
      "started_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalLastCommandResult": {
    "additional_properties": false,
    "fields": {
      "last_command": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalLastCommand"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalLifecycle": {
    "kind": "enum",
    "values": [
      "launching",
      "adopting",
      "running",
      "exited",
      "tombstoned"
    ]
  },
  "TerminalModifiers": {
    "additional_properties": false,
    "fields": {
      "alt": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "caps_lock": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "control": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "num_lock": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "shift": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "super": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TerminalPlacement": {
    "additional_properties": false,
    "fields": {
      "already_exited": {
        "nullable": false,
        "presence": "required",
        "since": 11,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "exit": {
        "nullable": true,
        "presence": "required",
        "since": 11,
        "type": {
          "kind": "ref",
          "name": "TerminalExit"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "lifecycle": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalLifecycle"
        }
      },
      "pane": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "pane_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "replayed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "screen": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tab_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_resource_id": {
        "capability": "detached-terminals-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "workspace": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_id": {
        "capability": "terminal-public-ids-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalPortsListener": {
    "additional_properties": false,
    "fields": {
      "bound": {
        "description": "The loopback address that accepted the daemon's connect: 127.0.0.1 or ::1.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "host": {
        "description": "The host as the terminal printed it: localhost, 127.0.0.1, 0.0.0.0, [::1], ...",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "port": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "url": {
        "description": "The printed URL, or http://HOST:PORT/ when the text had no scheme.",
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalPortsResult": {
    "additional_properties": false,
    "constraints": [
      "Ports come from the terminal's text (the active screen with scrollback, the last 1 MiB) on loopback or wildcard hosts, newest mention first, at most 32.",
      "A port is listed only when a TCP connect to 127.0.0.1 or ::1 succeeds within 150 ms."
    ],
    "fields": {
      "closed": {
        "description": "Ports the text names that refused the connect.",
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "uint16"
          },
          "kind": "array"
        }
      },
      "listeners": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "TerminalPortsListener"
          },
          "kind": "array"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "TerminalReadRangeResult": {
    "additional_properties": false,
    "fields": {
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "text": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "truncated": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TerminalRecord": {
    "additional_properties": false,
    "fields": {
      "exit": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalExit"
        }
      },
      "launch_spec": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "lifecycle": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalLifecycle"
        }
      },
      "terminal_id": {
        "constraints": [
          {
            "format": "UUIDv4 hex without dashes",
            "pattern": "^[0-9a-f]{32}$"
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_incarnation": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalRegistryEvent": {
    "additional_properties": false,
    "fields": {
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "mutation_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "result": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "workspace_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "TerminalResourceHost": {
    "additional_properties": false,
    "fields": {
      "cpu_ns": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "memory_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "TerminalResourceProcess": {
    "additional_properties": false,
    "constraints": [
      "cpu_ns is cumulative user plus system CPU time since the process started.",
      "memory_bytes is the physical footprint on macOS and the resident set size on Linux."
    ],
    "fields": {
      "cpu_ns": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "memory_bytes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "ppid": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "TerminalResources": {
    "additional_properties": false,
    "constraints": [
      "processes lists the shell first, then every descendant breadth-first, each pid once, at most 512.",
      "truncated is true when the tree had more than 512 processes.",
      "host is null for a PTY the daemon owns itself."
    ],
    "fields": {
      "host": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalResourceHost"
        }
      },
      "pid": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "processes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "TerminalResourceProcess"
          },
          "kind": "array"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "terminal_id": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "truncated": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "TerminalResourcesResult": {
    "additional_properties": false,
    "constraints": [
      "sampled_at_ns is a monotonic clock in nanoseconds (macOS CLOCK_UPTIME_RAW, Linux CLOCK_MONOTONIC), comparable only between replies of one daemon host.",
      "missing lists requested surfaces that do not exist or are not PTY surfaces."
    ],
    "fields": {
      "missing": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "sampled_at_ns": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "terminals": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "TerminalResources"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "TerminalResumeCommandResult": {
    "additional_properties": false,
    "fields": {
      "command": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "Tree": {
    "additional_properties": false,
    "fields": {
      "changed": {
        "capability": "workspace-list-delta-v1",
        "constraints": [
          "With delta: every workspace entry that changed past the cursor, as the whole tree renders it; replace the entry with the same id, or add it."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Workspace"
          },
          "kind": "array"
        }
      },
      "delta": {
        "capability": "workspace-list-delta-v1",
        "constraints": [
          "True when the reply answers since with only what changed: workspaces is then empty; apply changed and removed to the tree you hold."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "epoch": {
        "capability": "workspace-list-delta-v1",
        "constraints": [
          "Opaque, random per daemon run; only in replies to a request with since. Send it back in since."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "generation": {
        "capability": "workspace-registry-v1",
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "groups": {
        "description": "The sidebar workspace groups.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "WorkspaceGroup"
          },
          "kind": "array"
        }
      },
      "held": {
        "capability": "list-workspaces-have-v1",
        "constraints": [
          "True when the reply answers have: a delta against the rows the client said it holds."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "lines_written_before_read": {
        "description": "How many lines the connection had written when the tree was read: a later line may carry a change the tree lacks.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "next": {
        "capability": "list-workspaces-page-v1",
        "constraints": [
          "With limit: the after of the next page, on every page that is not the last."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "order": {
        "capability": "workspace-list-delta-v1",
        "constraints": [
          "With delta, when the order of the workspaces changed: every id, in the tree's order."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "page_tree_revision": {
        "capability": "list-workspaces-snapshot-v1",
        "constraints": [
          "With snapshot: the tree_revision the daemon had when it copied the tree for the snapshot; every page of one snapshot carries the same one."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pane_revision": {
        "nullable": false,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "registry_id": {
        "capability": "workspace-registry-v1",
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "removed": {
        "capability": "workspace-list-delta-v1",
        "constraints": [
          "With delta: the ids of the workspaces no longer in the tree."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Id"
          },
          "kind": "array"
        }
      },
      "renumbered": {
        "capability": "list-workspaces-have-v1",
        "constraints": [
          "With held: for each row the client named whose digest has the same first 12 characters (always, whether or not its numbers changed: a client addresses terminals and panes by them), the workspace id and then its slot numbers: for each screen its id, active_pane, zoomed_pane, the numbers of its layout (a leaf's pane; a split's split, then a, then b; a stack's panes, then expanded), each column's id, layout and each of its rows' id and layout, then each pane's id and each of its tabs' surface. A place that holds no number is skipped."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          },
          "kind": "array"
        }
      },
      "renumbered_h": {
        "capability": "list-workspaces-have-v1",
        "constraints": [
          "With held: the last 8 characters of the digest (h) each renumbered row has now, in renumbered's order. A row's first 12 characters are the ones the client holds."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "seq": {
        "capability": "workspace-list-delta-v1",
        "constraints": [
          "Only in replies to a request with since. Send it back in since."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "since_stale": {
        "capability": "list-workspaces-snapshot-v1",
        "constraints": [
          "True when since came with limit and the daemon cannot answer its cursor: workspaces is empty; keep what you hold with no tree_revision."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "snapshot": {
        "capability": "list-workspaces-snapshot-v1",
        "constraints": [
          "With snapshot on a limit page: the id of the snapshot the page was cut from; send it with after on the next page."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "snapshot_expired": {
        "capability": "list-workspaces-snapshot-v1",
        "constraints": [
          "True when a page named a snapshot the connection does not hold (expired, replaced or done): workspaces is empty; read again from the first page."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "optional",
        "since": 9,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "too_large": {
        "capability": "list-workspaces-snapshot-v1",
        "constraints": [
          "True when a request without limit, from a connection that declared list-workspaces-snapshot-v1, would answer a whole tree past the frame cap: workspaces is empty; read the list as snapshot pages."
        ],
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "total": {
        "capability": "list-workspaces-limit-v1",
        "constraints": [
          "With limit: the number of workspaces in the session."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "tree_revision": {
        "capability": "list-workspaces-known-v1",
        "constraints": [
          "Opaque revision of everything the tree shows; only in replies to a request with known. Send it back in known."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "unchanged": {
        "capability": "list-workspaces-known-v1",
        "constraints": [
          "True when the request's known tree is current: workspaces is then empty, and the client keeps the tree it holds."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "workspace_revision": {
        "capability": "workspace-registry-v1",
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "workspaces": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Workspace"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "ViewAttachmentOutcome": {
    "kind": "enum",
    "values": [
      "applied",
      "passive",
      "superseded"
    ]
  },
  "ViewportPaneWidthResult": {
    "additional_properties": false,
    "fields": {
      "width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float32"
        }
      }
    },
    "kind": "object"
  },
  "ViewportSplitWidth": {
    "additional_properties": false,
    "fields": {
      "split": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "float64"
        }
      }
    },
    "kind": "object"
  },
  "VtStateResult": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "data": {
        "constraints": [
          {
            "encoding": "standard base64"
          }
        ],
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "kitty_graphics_state": {
        "nullable": false,
        "presence": "optional",
        "since": 10,
        "type": {
          "kind": "ref",
          "name": "KittyGraphicsState"
        }
      },
      "kitty_image_aliases": {
        "nullable": false,
        "presence": "optional",
        "since": 9,
        "type": {
          "items": {
            "kind": "ref",
            "name": "KittyImageAlias"
          },
          "kind": "array"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      }
    },
    "kind": "object"
  },
  "WaitForResult": {
    "additional_properties": false,
    "fields": {
      "elapsed_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "matched": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": true
        }
      },
      "text": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "Workspace": {
    "additional_properties": false,
    "fields": {
      "active": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "app": {
        "description": "The app an app workspace shows.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "color": {
        "description": "The workspace color.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "group": {
        "description": "The sidebar group the workspace is in.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "h": {
        "description": "The row's digest, for a connection that declared list-workspaces-row-digest-v1: sent back in have.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "icon": {
        "description": "The workspace icon.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "keep_awake": {
        "description": "workspace-keep-awake-v1: the freeing timer never ends this workspace's shells.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "key": {
        "capability": "workspace-registry-v1",
        "constraints": [
          {
            "format": "lowercase canonical UUID"
          }
        ],
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "kind": {
        "description": "What the workspace is.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "enum",
          "values": [
            "normal",
            "home",
            "app"
          ]
        }
      },
      "label": {
        "description": "workspace-label-v1: the name the workspace's sidebar row shows, as the frontend drawing it published it (set-workspace-label). In memory only.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "marked_unread": {
        "description": "The person marked the workspace unread.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name_revision": {
        "capability": "workspace-name-source-v1",
        "constraints": [
          {
            "format": "decimal uint64"
          }
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name_source": {
        "capability": "workspace-name-source-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "NameSource"
        }
      },
      "pinned": {
        "description": "The workspace is pinned.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "recovered": {
        "description": "workspace-recovered-v1: every tab is a recovered terminal.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "resource_id": {
        "description": "The workspace's public id.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "screen_groups": {
        "description": "The workspace's screen group runs.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "items": {
            "kind": "ref",
            "name": "ScreenGroupRun"
          },
          "kind": "array"
        }
      },
      "screens": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "Screen"
          },
          "kind": "array"
        }
      },
      "short_id": {
        "constraints": [
          {
            "pattern": "^[a-z0-9]{6}$"
          }
        ],
        "nullable": false,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "description": "The workspace title.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "unread_count": {
        "description": "Tabs with an unread notification.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "WorkspaceFirstTab": {
    "kind": "tagged_union",
    "tag": "kind",
    "variants": {
      "browser": {
        "additional_properties": false,
        "fields": {
          "activate": {
            "default": true,
            "nullable": false,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "boolean"
            }
          },
          "cols": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "uint16"
            }
          },
          "engine": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "favicon_url": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "idempotency_key": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "kind": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "literal",
              "value": "browser"
            }
          },
          "owner": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "profile_id": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "rows": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "uint16"
            }
          },
          "title": {
            "default": null,
            "nullable": true,
            "presence": "optional",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          },
          "url": {
            "nullable": false,
            "presence": "required",
            "type": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "kind": "object"
      }
    }
  },
  "WorkspaceGroup": {
    "additional_properties": false,
    "fields": {
      "collapsed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "color": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "name": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "WorkspaceMutationResult": {
    "additional_properties": false,
    "fields": {
      "changed": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "closed_ids": {
        "description": "close-workspace with end_terminals and report_closed_ids: the closed.list groups the close stored, oldest first; closed.reopen of each restores exactly what it closed.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "first_tab": {
        "description": "create-workspace with first_tab (workspace-first-tab-v1): the new-frontend-browser-tab reply for the workspace's first tab.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "replayed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "ZoomPaneResult": {
    "additional_properties": false,
    "fields": {
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "zoomed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "zoomed_pane": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  }
};
export const COMMAND_SCHEMAS: Readonly<Record<string, CommandSchema>> = {
  "ack-tab-notifications": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "add-screens-to-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "screens": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "add-tabs-to-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surfaces": {
          "aliases": [
            "tabs"
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "TabRef"
            },
            "kind": "array"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "api-describe": {
    "request": {
      "additional_properties": false,
      "fields": {
        "method": {
          "constraints": [
            "The mux command name from sdk-schema.json or resource-api-v2 operation name from resource-operations-v2.json to describe."
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "api-list": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "api-llms": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "apply-layout": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "layout must contain at least one leaf or stack member.",
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "layout": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "DeclarativeLayout"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ApplyLayoutResult"
    }
  },
  "attach-surface": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "cols and rows must be supplied together.",
        "Browser surfaces reject mode:render.",
        "expected_generation and expected_terminal_id must be supplied together and match the current daemon and terminal.",
        "snapshot \"ghostsnp\" with the host's snapshot_version starts the byte stream with a snapshot event instead of vt-state; another version gets the byte replay. viewer_backlog_bytes (default 8388608 = 8 MiB, set per attach, no daemon setting; clamped to 65536..8388608) bounds the viewer's backlog; overflow resyncs by snapshot."
      ],
      "fields": {
        "cols": {
          "capability": "attach-initial-size",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "expected_generation": {
          "capability": "attach-identity-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_terminal_id": {
          "capability": "attach-identity-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "hybrid_frame": {
          "capability": "agent-cli-hybrid-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "hybrid_stream": {
          "capability": "agent-cli-hybrid-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mode": {
          "default": "bytes",
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "enum",
            "values": [
              "bytes",
              "render"
            ]
          }
        },
        "output_coalesce_ms": {
          "capability": "attach-output-coalesce-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "replay_history_rows": {
          "capability": "attach-replay-history-rows-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "replay_history_start": {
          "capability": "attach-replay-history-window-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "resume_generation": {
          "capability": "terminal-resume-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "resume_max_bytes": {
          "capability": "terminal-resume-bounded-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "resume_offset": {
          "capability": "terminal-resume-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "rows": {
          "capability": "attach-initial-size",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "snapshot": {
          "capability": "terminal-snapshot-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "snapshot_images": {
          "capability": "terminal-snapshot-images-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "snapshot_local_history": {
          "capability": "terminal-snapshot-local-history-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "snapshot_version": {
          "capability": "terminal-snapshot-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "surface": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "viewer_backlog_bytes": {
          "capability": "terminal-snapshot-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "bind-conversation-tab-session": {
    "request": {
      "additional_properties": false,
      "fields": {
        "expected_session": {
          "description": "The tab's current session, or null for a tab without one; the bind applies only when it matches.",
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "harness": {
          "default": null,
          "description": "The agent the session runs, as its machine's acpmux reports it; written in the same commit. A bind of the tab's own session with another harness changes the harness alone.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "session": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationTabRecord"
          }
        },
        "replayed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    }
  },
  "browser-activate": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-back": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-forward": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-frame-presented": {
    "request": {
      "additional_properties": false,
      "fields": {
        "frame_seq": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-host-provider": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "BrowserHostProviderResult"
    }
  },
  "browser-insert-text": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "text": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-key": {
    "request": {
      "additional_properties": false,
      "fields": {
        "code": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "kind": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "enum",
            "values": [
              "down",
              "up"
            ]
          }
        },
        "modifiers": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "text": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "windows_virtual_key_code": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-key-press": {
    "request": {
      "additional_properties": false,
      "fields": {
        "code": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "modifiers": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "text": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "windows_virtual_key_code": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-mouse": {
    "request": {
      "additional_properties": false,
      "fields": {
        "button": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "click_count": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "frame_seq": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "kind": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "enum",
            "values": [
              "down",
              "up",
              "move"
            ]
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "x_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "y_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-mouse-guarded": {
    "request": {
      "additional_properties": false,
      "fields": {
        "button": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "click_count": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "frame_seq": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "kind": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "enum",
            "values": [
              "down",
              "up",
              "move"
            ]
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "x_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "y_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-navigate": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-reload": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-wheel": {
    "request": {
      "additional_properties": false,
      "fields": {
        "delta_y_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "frame_seq": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "x_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "y_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "browser-wheel-guarded": {
    "request": {
      "additional_properties": false,
      "fields": {
        "delta_y_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "frame_seq": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "x_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "y_px": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "cancel-creating-input": {
    "request": {
      "additional_properties": false,
      "fields": {
        "terminal_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "cancelled": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "chief-inspect": {
    "request": {
      "additional_properties": false,
      "fields": {
        "path": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "query": {
          "default": {},
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "body": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "error": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "status": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    }
  },
  "chief-work": {
    "request": {
      "additional_properties": false,
      "fields": {
        "chief": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "agents": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ChiefWorkAgent"
            },
            "kind": "array"
          }
        },
        "taskSources": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "tasks": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ChiefWorkTask"
            },
            "kind": "array"
          }
        },
        "truncated": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "clear-history": {
    "request": {
      "additional_properties": false,
      "fields": {
        "fallback_key": {
          "capability": "clear-history-key-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "ref",
            "name": "TerminalKeyInput"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "clear-window-title": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "client-focus": {
    "request": {
      "additional_properties": false,
      "fields": {
        "client_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "pane": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "tab": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    }
  },
  "close-pane": {
    "request": {
      "additional_properties": false,
      "fields": {
        "close_sizing": {
          "capability": "close-sizing-policy-v1",
          "default": null,
          "description": "Atomic post-close equalization policy applied in the same layout commit after capturing reopen history.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "CloseSizingPolicy"
          }
        },
        "end_terminals": {
          "capability": "batch-close-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "close-provider-managed-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "workspace and key must identify the same live provider-managed workspace."
      ],
      "fields": {
        "authority": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ProviderWorkspaceMutationResult"
    }
  },
  "close-screen": {
    "request": {
      "additional_properties": false,
      "fields": {
        "end_terminals": {
          "capability": "batch-close-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "screen": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "close-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "end_terminals": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "close-surface": {
    "request": {
      "additional_properties": false,
      "fields": {
        "close_sizing": {
          "capability": "close-sizing-policy-v1",
          "default": null,
          "description": "Atomic post-close equalization policy applied in the same layout commit after capturing reopen history.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "CloseSizingPolicy"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "close-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "close_sizing": {
          "capability": "close-sizing-policy-v1",
          "default": null,
          "description": "Atomic post-close equalization policy applied in the same layout commit after capturing reopen history.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "CloseSizingPolicy"
          }
        },
        "end_terminals": {
          "capability": "batch-close-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "closed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminals": {
          "description": "With end_terminals: the member terminals the close ended.",
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "TabGroupEndedTerminal"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "close-tabs": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "surfaces holds 1 to 4096 live tab placements.",
        "origin and mutation_id are either both present or both absent.",
        "expected_generation and expected_revision are rejected."
      ],
      "fields": {
        "close_sizing": {
          "capability": "close-sizing-policy-v1",
          "default": null,
          "description": "Atomic post-close equalization policy applied in the same layout commit after capturing reopen history.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "CloseSizingPolicy"
          }
        },
        "end_terminals": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "reason": {
          "capability": "close-reason-v1",
          "default": null,
          "description": "The close is not recorded in the closed history (session_end).",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "CloseReason"
          }
        },
        "surfaces": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "TabRef"
            },
            "kind": "array"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "close-terminal": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "origin and mutation_id are either both present or both absent.",
        "Exactly one of terminal_id or tab is present; tab needs capability terminal-by-tab-v1."
      ],
      "fields": {
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "tab": {
          "capability": "terminal-by-tab-v1",
          "constraints": [
            {
              "format": "public tab resource id (tab_resource_id); needs capability terminal-by-tab-v1",
              "pattern": "^tab_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_incarnation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "CloseTerminalResult"
    }
  },
  "close-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "At least one of workspace and key must be supplied; both must identify the same workspace when supplied.",
        "origin and mutation_id are either both present or both absent."
      ],
      "fields": {
        "end_terminals": {
          "capability": "batch-close-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "if_empty": {
          "capability": "close-workspace-if-empty-v1",
          "default": false,
          "description": "Close only when the workspace has no tab at commit time; otherwise workspace_not_empty and no change.",
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "key": {
          "capability": "workspace-registry-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "reason": {
          "capability": "close-reason-v1",
          "default": null,
          "description": "With end_terminals: the close is not recorded in the closed history (session_end).",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "CloseReason"
          }
        },
        "report_closed_ids": {
          "default": false,
          "description": "With end_terminals: the result names closed_ids, the closed.list groups the close stored. Opt-in so older decoders keep the result shape; a daemon that predates it ignores the field.",
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "WorkspaceMutationResult"
    }
  },
  "cloud-attachment-link": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "hash": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "variant": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "expires_in_ms": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "path": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "cloud-attachment-read": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "hash": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "length": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "offset": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "variant": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "byte_count": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "data": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "eof": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "hash": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mime_type": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "offset": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    }
  },
  "cloud-attachment-upload": {
    "request": {
      "additional_properties": false,
      "fields": {
        "byte_count": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "data": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "duration_ms": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "height": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "mime_type": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "offset": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "op": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "piece": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "poster": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "preview": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "sha256": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "upload": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "width": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "needs": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "received": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "stored": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "additional_properties": false,
            "fields": {
              "byte_count": {
                "nullable": false,
                "presence": "required",
                "type": {
                  "kind": "scalar",
                  "name": "uint64"
                }
              },
              "hash": {
                "nullable": false,
                "presence": "required",
                "type": {
                  "kind": "scalar",
                  "name": "string"
                }
              },
              "mime_type": {
                "nullable": false,
                "presence": "required",
                "type": {
                  "kind": "scalar",
                  "name": "string"
                }
              },
              "poster": {
                "default": null,
                "nullable": true,
                "presence": "optional",
                "type": {
                  "additional_properties": false,
                  "fields": {
                    "byte_count": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "uint64"
                      }
                    },
                    "hash": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    },
                    "mime_type": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    }
                  },
                  "kind": "object"
                }
              },
              "preview": {
                "default": null,
                "nullable": true,
                "presence": "optional",
                "type": {
                  "additional_properties": false,
                  "fields": {
                    "byte_count": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "uint64"
                      }
                    },
                    "hash": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    },
                    "mime_type": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    }
                  },
                  "kind": "object"
                }
              }
            },
            "kind": "object"
          }
        },
        "upload": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "cloud-conversation-history": {
    "request": {
      "additional_properties": false,
      "fields": {
        "before_seq": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-live": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-op": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "idempotency_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "op": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "origin": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-presence": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "viewing": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-run": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after_seq": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "agent": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "run": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-runs": {
    "request": {
      "additional_properties": false,
      "fields": {
        "agent": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "before_started_at": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-snapshot": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "tail": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-subscribe": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-thread": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after_seq": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "root": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-typing": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "on": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-conversation-unsubscribe": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-environment": {
    "request": {
      "additional_properties": false,
      "fields": {
        "access_token": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "action": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "params": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "platform_origin": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-host-replica-clear": {
    "request": {
      "additional_properties": false,
      "fields": {
        "purge": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-host-replica-set": {
    "request": {
      "additional_properties": false,
      "fields": {
        "api_base_url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "client_version": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expires_at": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "host_name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "install_token": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-host-replica-status": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-inbox-list": {
    "request": {
      "additional_properties": false,
      "fields": {
        "cursor": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "include_archived": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-inbox-op": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "idempotency_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "op": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-inbox-subscribe": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-inbox-unsubscribe": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-mux-ack": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "seq": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-mux-subscribe": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-mux-unsubscribe": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-participant-avatar-get": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "participant_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-requests-list": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-selfhost-info": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-session-clear": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-session-set": {
    "request": {
      "additional_properties": false,
      "fields": {
        "access_token": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "api_base_url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "auth": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "client_version": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expires_at": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "cloud-session-status": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "computer-use-approvals": {
    "request": {
      "additional_properties": false,
      "fields": {
        "action": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "answer": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "app_id": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "id": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "computer-use-config": {
    "request": {
      "additional_properties": false,
      "fields": {
        "config": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "computer-use-endpoint": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "conversation-agent-token": {
    "request": {
      "additional_properties": false,
      "fields": {
        "participant": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "participant": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "token": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-attachment-link": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "hash": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "variant": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "expires_in_ms": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "path": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-attachment-read": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "hash": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "length": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "offset": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "variant": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "byte_count": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "data": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "eof": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "hash": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mime_type": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "offset": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-attachment-upload": {
    "request": {
      "additional_properties": false,
      "fields": {
        "byte_count": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "data": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "duration_ms": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "height": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "mime_type": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "offset": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "op": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "piece": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "poster": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "preview": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "sha256": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "upload": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "width": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "needs": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "received": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "stored": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "additional_properties": false,
            "fields": {
              "byte_count": {
                "nullable": false,
                "presence": "required",
                "type": {
                  "kind": "scalar",
                  "name": "uint64"
                }
              },
              "hash": {
                "nullable": false,
                "presence": "required",
                "type": {
                  "kind": "scalar",
                  "name": "string"
                }
              },
              "mime_type": {
                "nullable": false,
                "presence": "required",
                "type": {
                  "kind": "scalar",
                  "name": "string"
                }
              },
              "poster": {
                "default": null,
                "nullable": true,
                "presence": "optional",
                "type": {
                  "additional_properties": false,
                  "fields": {
                    "byte_count": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "uint64"
                      }
                    },
                    "hash": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    },
                    "mime_type": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    }
                  },
                  "kind": "object"
                }
              },
              "preview": {
                "default": null,
                "nullable": true,
                "presence": "optional",
                "type": {
                  "additional_properties": false,
                  "fields": {
                    "byte_count": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "uint64"
                      }
                    },
                    "hash": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    },
                    "mime_type": {
                      "nullable": false,
                      "presence": "required",
                      "type": {
                        "kind": "scalar",
                        "name": "string"
                      }
                    }
                  },
                  "kind": "object"
                }
              }
            },
            "kind": "object"
          }
        },
        "upload": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-bind": {
    "request": {
      "additional_properties": false,
      "fields": {
        "participant": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "token": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "participant": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-create": {
    "request": {
      "additional_properties": false,
      "fields": {
        "actor": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "idempotency_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "participants": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "title": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationSummary"
          }
        },
        "replayed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-draft": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "done": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "fresh": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "harness": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "kind": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "segment": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "seq": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "text": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "truncated": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "turn": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "published": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-history": {
    "request": {
      "additional_properties": false,
      "fields": {
        "before_seq": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "messages": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationMessage"
            },
            "kind": "array"
          }
        },
        "threads": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationThreadSummary"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-import": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "messages": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationImportMessage"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationSummary"
          }
        },
        "imported": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "uint64"
            },
            "kind": "array"
          }
        },
        "skipped": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-inbox-op": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "op": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "op_id": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "marked_unread": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "participant": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pin_position": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "pinned": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-link-resolve": {
    "request": {
      "additional_properties": false,
      "fields": {
        "url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationSummary"
          }
        },
        "message": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ConversationMessage"
          }
        },
        "path": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "thread_root": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "truncated": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-list": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversations": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationSummary"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-live": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "runs": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        },
        "type": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "literal",
            "value": "run.live"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-live-publish": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "frame": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "conversation-op": {
    "request": {
      "additional_properties": false,
      "fields": {
        "actor": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "idempotency_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "op": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "change": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationChange"
          }
        },
        "replayed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "rev": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "seq": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "transaction": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-run": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after_rev": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "run": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "has_more": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "run": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "steps": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-run-append": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "run": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "steps": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "run": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "steps": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-runs": {
    "request": {
      "additional_properties": false,
      "fields": {
        "answers": {
          "capability": "conversation-run-answers-v1",
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "before_started_at": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "turns": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "has_more": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "runs": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-scheduled-list": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "scheduled": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-scheduled-op": {
    "request": {
      "additional_properties": false,
      "fields": {
        "op": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "change": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "removed": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "replayed": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "rev": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "scheduled": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-search": {
    "request": {
      "additional_properties": false,
      "fields": {
        "limit": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "query": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "hits": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationSearchHit"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-snapshot": {
    "request": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "tail": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationSummary"
          }
        },
        "messages": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationMessage"
            },
            "kind": "array"
          }
        },
        "threads": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationThreadSummary"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-thread": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after_seq": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "root": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "has_more": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "replies": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ConversationMessage"
            },
            "kind": "array"
          }
        },
        "root": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationMessage"
          }
        },
        "thread": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationThreadSummary"
          }
        }
      },
      "kind": "object"
    }
  },
  "conversation-typing": {
    "request": {
      "additional_properties": false,
      "fields": {
        "actor": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "on": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "copy": {
    "request": {
      "additional_properties": false,
      "fields": {
        "mode": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "enum",
            "values": [
              "screen",
              "selection",
              "scrollback"
            ]
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "CopyResult"
    }
  },
  "create-bookmark": {
    "request": {
      "additional_properties": false,
      "fields": {
        "bookmark": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "browser_profile_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "created_ms": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "favicon_key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "kind": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "parent": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "source_key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "title": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "BookmarkChangeResult"
    }
  },
  "create-browser-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "icon": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "source": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "create-personal-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "collapsed": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "profile": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "create-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "default_session_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "defaults": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "follows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "icon": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "profile": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "theme": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "create-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "screens": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "create-surface-with-receipt": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "operation is one of new-tab, run-command, new-browser-tab, new-workspace, new-screen, new-pane, new-pane-right, split-right, or split-down.",
        "Each operation admits only its documented selector and option fields.",
        "idempotency_key names one execution attempt and defaults to receipt.",
        "cols and rows must be supplied together."
      ],
      "fields": {
        "argv": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "cwd": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "idempotency_key": {
          "capability": "creation-attempt-keys-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "operation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "receipt": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "selector_fallbacks": {
          "default": [],
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "ResourceSelectors"
            },
            "kind": "array",
            "max_items": 7
          }
        },
        "selectors": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ResourceSelectors"
          }
        },
        "url": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "width": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "create-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surfaces": {
          "aliases": [
            "tabs"
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "TabRef"
            },
            "kind": "array"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "create-terminal": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "At least one of workspace and key must be supplied unless detached is true; when both are supplied they must identify the same workspace. detached forbids workspace and key.",
        "create_workspace requires key, origin and mutation_id, and forbids workspace and detached.",
        "argv and command are mutually exclusive and must be nonempty when supplied.",
        "cols and rows must be supplied together.",
        "origin and mutation_id are either both present or both absent.",
        "terminal_id may be supplied only when origin and mutation_id are both present."
      ],
      "fields": {
        "argv": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array",
            "min_items": 1
          }
        },
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "command": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "create_workspace": {
          "capability": "create-terminal-workspace-v1",
          "default": false,
          "description": "Make the workspace first when no workspace has key: a workspace and its first terminal in one request. Needs key and mutation_id, and takes no workspace.",
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "cwd": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "detached": {
          "capability": "detached-terminals-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "env": {
          "capability": "terminal-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "keep": {
          "capability": "terminal-reap-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "shell_args": {
          "capability": "terminal-shell-args-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "terminal_id": {
          "constraints": [
            {
              "format": "32-character lowercase UUIDv4 hex without dashes",
              "pattern": "^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "workspace_name": {
          "capability": "create-terminal-workspace-v1",
          "default": null,
          "description": "The name of the workspace create_workspace makes.",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalPlacement"
    }
  },
  "create-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "origin and mutation_id are either both present or both absent.",
        "At most 4096 live workspaces may exist; tombstoned keys cannot be reused."
      ],
      "fields": {
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "first_tab": {
          "capability": "workspace-first-tab-v1",
          "default": null,
          "description": "The workspace's first tab, made in the same request: {kind: \"browser\"} with the fields of new-frontend-browser-tab except pane, workspace, split and after. A first tab that cannot be made takes the workspace back; a replayed create replays a keyed tab and makes no second unkeyed one. The reply's first_tab is new-frontend-browser-tab's reply.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "WorkspaceFirstTab"
          }
        },
        "key": {
          "constraints": [
            {
              "format": "lowercase canonical UUID"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "constraints": [
            {
              "max_utf8_bytes": 1024
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name_source": {
          "default": null,
          "description": "user: name is exactly what the caller asked for (agents chat new --name), pinned like a rename at name_revision 1 so no automatic name or chat title replaces it. Absent or auto: a starting name the automatic namer may replace.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "NameSource"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "WorkspaceMutationResult"
    }
  },
  "create-workspace-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "collapsed": {
          "default": null,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "delete-bookmark": {
    "request": {
      "additional_properties": false,
      "fields": {
        "bookmark": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "deleted": {
          "description": "The deleted node's id first, then its descendants.",
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "replayed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "delete-browser-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "delete-personal-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "delete-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "move_to": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "delete-saved-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "saved": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "delete-saved-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "saved": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "deleted": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "saved": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "delete-terminal-commands": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of ids, started_since_ms or all.",
        "ids holds 1 to 1000 decimal strings; started_since_ms is a decimal string."
      ],
      "fields": {
        "all": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "ids": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array",
            "min_items": 1
          }
        },
        "started_since_ms": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalCommandDeleteResult"
    }
  },
  "delete-workspace-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "describe-api": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "detach-attached-view": {
    "request": {
      "additional_properties": false,
      "fields": {
        "lease": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "view": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Relay sub-view name; exactly one of lease or view."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "AttachedViewOutcomeResult"
    }
  },
  "detach-client": {
    "request": {
      "additional_properties": false,
      "fields": {
        "by": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Defaults to the requester's identity."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "SizeDetachActor"
          }
        },
        "client": {
          "constraints": [
            "uint64 client id, or a participant id; a relay sub-view id detaches only that view."
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "DetachClientTarget"
          }
        },
        "surface": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Resolves a participant id on this terminal only; participant ids are per terminal."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "device-setup": {
    "request": {
      "additional_properties": false,
      "fields": {
        "allow_agents": {
          "description": "Turn on the agents permission (the person's click in the app).",
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "device": {
          "description": "A device id, name or address, as `cmux device list` shows it.",
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "dry_run": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "verb": {
          "description": "setup (every step) or start (reach, login item and start).",
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "export-layout": {
    "request": {
      "additional_properties": false,
      "fields": {
        "screen": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ExportLayoutResult"
    }
  },
  "feed-local-handoff-abort": {
    "request": {
      "additional_properties": false,
      "fields": {
        "item": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "feed-local-handoff-begin": {
    "request": {
      "additional_properties": false,
      "fields": {
        "item": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "feed-local-handoff-done": {
    "request": {
      "additional_properties": false,
      "fields": {
        "home": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "item": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "feed-local-list": {
    "request": {
      "additional_properties": false,
      "fields": {
        "state": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "unread": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "feed-local-read": {
    "request": {
      "additional_properties": false,
      "fields": {
        "items": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "float-pane": {
    "request": {
      "additional_properties": false,
      "fields": {
        "h": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "mode": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "w": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "x": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "y": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "flush-launch-snapshot": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "flushed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "focus-direction": {
    "request": {
      "additional_properties": false,
      "fields": {
        "dir": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "PaneDirection"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "FocusDirectionResult"
    }
  },
  "focus-pane": {
    "request": {
      "additional_properties": false,
      "fields": {
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "forget-session": {
    "request": {
      "additional_properties": false,
      "fields": {
        "force": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "get-blob": {
    "request": {
      "additional_properties": false,
      "fields": {
        "blob": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "get-browser-provider": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "BrowserProviderSnapshot"
    }
  },
  "get-cell-pixels": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "GetCellPixelsResult"
    }
  },
  "get-frontend-browser-history": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "get-frontend-projection": {
    "request": {
      "additional_properties": false,
      "fields": {
        "frontend": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "scope": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "subject_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "FrontendProjection"
    }
  },
  "get-host-size-policy": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "GetHostSizePolicyResult"
    }
  },
  "get-size-state": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "GetSizeStateResult"
    }
  },
  "history-search": {
    "request": {
      "additional_properties": false,
      "fields": {
        "kinds": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "query": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "hits": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "HistorySearchHit"
            },
            "kind": "array"
          }
        },
        "took_us": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    }
  },
  "home-inbox": {
    "request": {
      "additional_properties": false,
      "fields": {
        "ids": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "limit": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "offset": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "owners": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "scope": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "since": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "cloud": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "full": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "me": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "offset": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "order": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "removed": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "revision": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "rows": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "HomeInboxRow"
            },
            "kind": "array"
          }
        },
        "total": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "window": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "identify": {
    "request": {
      "additional_properties": false,
      "fields": {
        "machine_metadata": {
          "capability": "machine-identity-v1",
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "restore_progress": {
          "constraints": [
            "Answered while the owner restores its session too, at once, with lifecycle_ready false, placeholder session fields (registry_id and generation empty, revisions 0) and restore. Without it a restoring owner holds the request until the restore ends. A ready owner ignores it."
          ],
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "revisions": {
          "constraints": [
            "Adds api_revision, min_api_revision, api_version, min_api_version, crate_version, install and update_command to the reply. Off by default so strict older SDK decoders keep reading the reply."
          ],
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "IdentifyResult"
    }
  },
  "ids": {
    "request": {
      "additional_properties": false,
      "fields": {
        "kind": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "enum",
            "values": [
              "workspace",
              "screen",
              "pane",
              "surface"
            ]
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "IdsResult"
    }
  },
  "import-bookmarks": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "nodes": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "BookmarkImportNode"
            },
            "kind": "array"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "parent": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "replace": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "source_key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "count": {
          "description": "Nodes in the request, descendants included.",
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "replayed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "root_ids": {
          "description": "Top-level nodes written; in replace mode the kept folder first.",
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "import-session-organization": {
    "request": {
      "additional_properties": false,
      "fields": {
        "groups": {
          "default": [],
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        },
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspaces": {
          "default": [],
          "nullable": false,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "JsonValue"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "journal-frontend-event": {
    "request": {
      "additional_properties": false,
      "fields": {
        "event": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "FrontendJournalEvent"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "committed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "literal",
            "value": true
          }
        }
      },
      "kind": "object"
    }
  },
  "list-agents": {
    "request": {
      "additional_properties": false,
      "fields": {
        "state": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "AgentState"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ListAgentsResult"
    }
  },
  "list-bookmarks": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "bookmarks": {
          "description": "The whole tree in depth-first pre-order: the bar tree, then the other tree.",
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Bookmark"
            },
            "kind": "array"
          }
        },
        "bookmarks_revision": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    }
  },
  "list-clients": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "items": {
        "kind": "ref",
        "name": "ClientInfo"
      },
      "kind": "array"
    }
  },
  "list-notifications": {
    "request": {
      "additional_properties": false,
      "fields": {
        "limit": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "stats": {
          "default": false,
          "description": "true: the reply also carries agent_notice_stats.",
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "list-personal": {
    "request": {
      "additional_properties": false,
      "fields": {
        "known": {
          "capability": "list-personal-known-v1",
          "constraints": [
            "The registry (identify registry_id) and personal_revision of the list-personal reply the client holds. When both are current the result is {unchanged: true, registry_id, personal_revision}: keep the reply you hold. Otherwise the whole reply."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "ListPersonalKnown"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "list-saved-screen-groups": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "list-saved-tab-groups": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "saved_groups": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "SavedTabGroupRecord"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "list-tab-groups": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "groups": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "TabGroupRun"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "list-terminal-commands": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "after_id is a decimal string.",
        "limit is 1 to 1000 (default 1000)."
      ],
      "fields": {
        "after_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "limit": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalCommandList"
    }
  },
  "list-terminals": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ListTerminalsResult"
    }
  },
  "list-workspace-groups": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "list-workspaces": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after": {
          "capability": "list-workspaces-page-v1",
          "constraints": [
            "With limit: skip this many workspaces in sidebar order first (the next of the page before). Ignored without limit."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "have": {
          "capability": "list-workspaces-have-v1",
          "constraints": [
            "With limit, from a connection that declared list-workspaces-slim-v2 and list-workspaces-row-digest-v1: the rows the client holds, whatever daemon run it read them from. The result is delta: true and held: true with the rows that differ from them (changed), the ids that are gone (removed), the slot numbers of the rows that differ only in those (renumbered, renumbered_h), groups, order, and the epoch and seq to send in since next. since_stale: true when the connection reads no digests or the reply would pass the catch-up's size. Takes precedence over since and known."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "ListWorkspacesHave"
          }
        },
        "known": {
          "capability": "list-workspaces-known-v1",
          "constraints": [
            "The identity and revisions of the whole tree the client holds ({} when none). When all are current the result is unchanged: true with empty workspaces; keep the tree you hold. Otherwise the whole tree with its tree_revision."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "ListWorkspacesKnown"
          }
        },
        "limit": {
          "capability": "list-workspaces-limit-v1",
          "constraints": [
            "Only the first limit workspaces in sidebar order, with total, and at most 64 KiB of rows (at least one row). A reply with fewer than total workspaces has no tree_revision."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "since": {
          "capability": "workspace-list-delta-v1",
          "constraints": [
            "The cursor of the last reply the client applied. When the daemon still holds every change past it, the result is delta: true with only the changed workspace entries (changed, keyed by id) and the ids that went away (removed); otherwise the whole tree. Both carry the epoch and seq to send next. Takes precedence over known, limit and after."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ListWorkspacesSince"
          }
        },
        "snapshot": {
          "capability": "list-workspaces-snapshot-v1",
          "constraints": [
            "With limit: true takes a snapshot for this page and the later ones; on every later page, the snapshot id the first page named. Each page of one snapshot is cut from one copy of the tree, so pages join with no gap and no repeat. A page naming a snapshot the connection does not hold answers snapshot_expired."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ListWorkspacesSnapshot"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "Tree"
    }
  },
  "live-auto": {
    "request": {
      "additional_properties": false,
      "fields": {
        "op": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "worktree": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "machine-listening-tcp": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "MachineListeningTcpResult"
    }
  },
  "machine-usage": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "MachineUsageResult"
    }
  },
  "mark-workspaces-provider-managed": {
    "request": {
      "additional_properties": false,
      "fields": {
        "authority": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "mint-terminal-renderer": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "ttl_ms": {
          "constraints": [
            {
              "maximum": 60000,
              "minimum": 1
            }
          ],
          "default": 30000,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "MintTerminalRendererResult"
    }
  },
  "mint-terminal-renderer-by-terminal": {
    "request": {
      "additional_properties": false,
      "fields": {
        "terminal": {
          "constraints": [
            {
              "pattern": "^term_[0-9a-f]{32}$"
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "ttl_ms": {
          "constraints": [
            {
              "maximum": 60000,
              "minimum": 1
            }
          ],
          "default": 30000,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "MintTerminalRendererResult"
    }
  },
  "move-bookmark": {
    "request": {
      "additional_properties": false,
      "fields": {
        "bookmark": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "parent": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "BookmarkChangeResult"
    }
  },
  "move-browser-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-column": {
    "request": {
      "additional_properties": false,
      "fields": {
        "direction": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ColumnMoveDirection"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-personal-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "index": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-screen": {
    "request": {
      "additional_properties": false,
      "fields": {
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "new_workspace": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "screen": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "new_workspace": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-tab": {
    "request": {
      "additional_properties": false,
      "fields": {
        "index": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "capability": "tab-drag-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "move-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "PaneRef"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "move-tab-group-to-column": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after_column": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "PaneRef"
          }
        },
        "screen": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "width": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "move-tab-group-to-new-workspace": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace_group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "move-tab-group-to-split": {
    "request": {
      "additional_properties": false,
      "fields": {
        "edge": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "PaneRef"
          }
        },
        "ratio": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        },
        "sizing": {
          "capability": "split-sizing-policy-v1",
          "default": null,
          "description": "Atomic split sizing policy applied in the same layout commit (even or halve).",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "SplitSizingPolicy"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "move-tab-to-column": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after_column": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "dock": {
          "capability": "dock-columns-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "ColumnPin"
          }
        },
        "keep_focus": {
          "capability": "tab-split-keep-focus-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "pane_id": {
          "capability": "tab-column-client-pane-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "respawn": {
          "capability": "tab-column-respawn-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "SplitRespawn"
          }
        },
        "screen": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "width": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-tab-to-new-workspace": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "name": {
          "capability": "tab-workspace-name-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-tab-to-split": {
    "request": {
      "additional_properties": false,
      "fields": {
        "edge": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "keep_focus": {
          "capability": "tab-split-keep-focus-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "pane_id": {
          "capability": "tab-split-client-pane-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "ratio": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        },
        "respawn": {
          "capability": "tab-split-respawn-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "SplitRespawn"
          }
        },
        "sizing": {
          "capability": "split-sizing-policy-v1",
          "default": null,
          "description": "Atomic split sizing policy applied in the same layout commit (even or halve).",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "SplitSizingPolicy"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-tab-to-workspace": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "capability": "tab-drag-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "move-terminal": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "origin and mutation_id are either both present or both absent."
      ],
      "fields": {
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_incarnation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "MoveTerminalResult"
    }
  },
  "move-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "At least one of workspace and key must be supplied; both must identify the same workspace when supplied.",
        "origin and mutation_id are either both present or both absent."
      ],
      "fields": {
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "index": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "key": {
          "capability": "workspace-registry-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "WorkspaceMutationResult"
    }
  },
  "move-workspace-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "move-workspace-to-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "new-browser-tab": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SurfaceResult"
    }
  },
  "new-conversation-tab": {
    "request": {
      "additional_properties": false,
      "fields": {
        "agent_session": {
          "capability": "agent-session-tabs-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "AgentSessionSource"
          }
        },
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "conversation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "owner": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "page": {
          "capability": "page-tabs-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "place": {
          "capability": "tab-create-place-v1",
          "default": null,
          "description": "Where the tab goes in the strip of pane. transaction then also names this creation for place.after_creation of a later create request of this connection. Needs pane; refused with workspace or split.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "TabPlace"
          }
        },
        "route": {
          "capability": "page-tab-route-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "split": {
          "capability": "conversation-tab-split-v1",
          "default": null,
          "description": "With pane: the tab goes in a new pane on that side of pane, in one pane.split commit whose one pane-added delta holds the pane with the tab and carries transaction.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ConversationTabSplit"
          }
        },
        "transaction": {
          "capability": "conversation-tab-transaction-v1",
          "default": null,
          "description": "Client transaction id (1 to 128 printable ASCII), echoed on the created tab's tab-added delta and in the result.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "content_resource_id": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "conversation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "ConversationTabRecord"
          }
        },
        "replayed": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "tab_resource_id": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "transaction": {
          "description": "The request's transaction, when it sent one.",
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "new-frontend-browser-tab": {
    "request": {
      "additional_properties": false,
      "fields": {
        "activate": {
          "default": true,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "after": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "engine": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "favicon_url": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "idempotency_key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "owner": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "place": {
          "capability": "tab-create-place-v1",
          "default": null,
          "description": "Where the tab goes in the strip of pane; it wins over after. Needs pane; refused with workspace or split.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "TabPlace"
          }
        },
        "profile_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "split": {
          "capability": "frontend-browser-tab-split-v1",
          "default": null,
          "description": "With pane: the tab goes in a new pane on that side of pane, in one pane.split commit whose one pane-added delta holds the pane with the tab; pane never lists it. Refused with after.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ConversationTabSplit"
          }
        },
        "title": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "transaction": {
          "capability": "tab-create-place-v1",
          "default": null,
          "description": "Name of this creation (1 to 128 printable ASCII): the tab-added delta of the tab and the result carry it, and a later create request of this connection names the creation by it in place.after_creation. Refused with workspace or split.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "capability": "frontend-browser-tab-workspace-v1",
          "default": null,
          "description": "Instead of pane: the tab goes in this workspace's active pane, or is the first tab of an empty workspace (no terminal is made for it to replace). Refused with split.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "new-pane": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "cwd": {
          "capability": "terminal-placement-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "env": {
          "capability": "terminal-placement-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "keep": {
          "capability": "terminal-reap-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "pane_id": {
          "capability": "split-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public pane id",
              "pattern": "^pane_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "shell_args": {
          "capability": "terminal-shell-args-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "tab_id": {
          "capability": "split-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public tab id",
              "pattern": "^tab_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "capability": "terminal-placement-env-v1",
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes)",
              "pattern": "^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "PaneSurfaceResult"
    }
  },
  "new-pane-right": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Omitted width defaults to two thirds.",
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "cwd": {
          "capability": "terminal-placement-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "env": {
          "capability": "terminal-placement-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "keep": {
          "capability": "terminal-reap-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "kind": {
          "capability": "pane-browser-kind-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "PaneKind"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "pane_id": {
          "capability": "split-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public pane id",
              "pattern": "^pane_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "shell_args": {
          "capability": "terminal-shell-args-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "side": {
          "capability": "column-left-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "ColumnSide"
          }
        },
        "tab_id": {
          "capability": "split-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public tab id",
              "pattern": "^tab_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "capability": "terminal-placement-env-v1",
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes)",
              "pattern": "^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "capability": "pane-browser-kind-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "width": {
          "constraints": [
            {
              "maximum": 1.0,
              "minimum": 0.1
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "PaneSurfaceResult"
    }
  },
  "new-remote-terminal-tab": {
    "request": {
      "additional_properties": false,
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "session_name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "title": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "new-row": {
    "request": {
      "additional_properties": false,
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "cwd": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "env": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "height_permille": {
          "constraints": [
            {
              "maximum": 1000,
              "minimum": 100
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "keep": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "pane_id": {
          "capability": "row-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public pane id",
              "pattern": "^pane_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "shell_args": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "tab_id": {
          "capability": "row-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public tab id",
              "pattern": "^tab_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes)",
              "pattern": "^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "NewRowResult"
    }
  },
  "new-screen": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "cwd": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "env": {
          "capability": "screen-terminal-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "icon": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "pinned": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "screen_name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "shell_args": {
          "capability": "screen-terminal-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "terminal_id": {
          "capability": "screen-terminal-env-v1",
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes)",
              "pattern": "^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SurfaceResult"
    }
  },
  "new-tab": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "cwd": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "env": {
          "capability": "terminal-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "keep": {
          "capability": "terminal-reap-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "place": {
          "capability": "tab-create-place-v1",
          "default": null,
          "description": "Where the tab goes in the strip of pane. Needs pane.",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "TabPlace"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "shell_args": {
          "capability": "terminal-shell-args-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "terminal_id": {
          "capability": "terminal-placement-env-v1",
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes)",
              "pattern": "^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "transaction": {
          "capability": "tab-create-place-v1",
          "default": null,
          "description": "Name of this creation (1 to 128 printable ASCII): the tab-added delta of the tab and the result carry it, and a later create request of this connection names the creation by it in place.after_creation.",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SurfaceResult"
    }
  },
  "new-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "name": {
          "constraints": [
            {
              "max_utf8_bytes": 1024
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SurfaceResult"
    }
  },
  "note-size-activity": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "view": {
          "constraints": [
            "Relay sub-view of this connection; omitted marks the caller's own view."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "NoteSizeActivityResult"
    }
  },
  "notify": {
    "request": {
      "additional_properties": false,
      "fields": {
        "body": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "level": {
          "default": "info",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "NotificationLevel"
          }
        },
        "source": {
          "capability": "notification-source-v1",
          "default": "cli",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "NotificationSource"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "title": {
          "constraints": [
            {
              "min_length": 1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "NotifyResult"
    }
  },
  "offer-link-to-phone": {
    "request": {
      "additional_properties": false,
      "fields": {
        "terminal_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "PhoneLinkOfferResult"
    }
  },
  "page-credential": {
    "request": {
      "additional_properties": false,
      "fields": {
        "page": {
          "constraints": [
            "A page id of the page-router table (capability page-credential-scoped-v1): any trusted local connection gets a single-use credential that admits only a WebSocket handshake whose Origin names that page and never carries the Cloud lease."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "pairing-response": {
    "request": {
      "additional_properties": false,
      "fields": {
        "approve": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "request": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "pane-neighbor": {
    "request": {
      "additional_properties": false,
      "fields": {
        "dir": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "PaneDirection"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "PaneNeighborResult"
    }
  },
  "park-tabs": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surfaces": {
          "aliases": [
            "tabs"
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "TabRef"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "paste-image": {
    "request": {
      "additional_properties": false,
      "fields": {
        "data": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "filename": {
          "capability": "terminal-file-paste-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "lease": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mime": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "offset": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "op": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "size": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "terminal_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "upload_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "accepted": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "pin-workspace": {
    "request": {
      "additional_properties": false,
      "fields": {
        "profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "ping": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "PingResult"
    }
  },
  "process-census": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "process-info": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ProcessInfoResult"
    }
  },
  "program-resume-records": {
    "request": {
      "additional_properties": false,
      "fields": {
        "terminal_id": {
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes); absent lists every terminal",
              "pattern": "^[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ProgramResumeRecordsResult"
    }
  },
  "put-blob": {
    "request": {
      "additional_properties": false,
      "fields": {
        "data": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "media_type": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "put-frontend-projection": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "origin and mutation_id are either both present or both absent.",
        "Serialized projection must be at most 1048576 bytes."
      ],
      "fields": {
        "expected_generation": {
          "default": null,
          "description": "Accepted by the current decoder but ignored for projection writes.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_projection_revision": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "description": "Accepted by the current decoder but ignored for projection writes.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "frontend": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "projection": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "schema_version": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "scope": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "subject_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "FrontendProjection"
    }
  },
  "put-session": {
    "request": {
      "additional_properties": false,
      "fields": {
        "capabilities": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "follow_with": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "machine_name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "session_name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "transport": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "quick-terminal": {
    "request": {
      "additional_properties": false,
      "fields": {
        "h": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "mode": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "screen": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "w": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "x": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        },
        "y": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "float64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "read-screen": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ReadScreenResult"
    }
  },
  "read-scrollback": {
    "request": {
      "additional_properties": false,
      "fields": {
        "count": {
          "constraints": [
            {
              "maximum": 65535,
              "minimum": 0
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "start": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ReadScrollbackResult"
    }
  },
  "reattach-view": {
    "request": {
      "additional_properties": false,
      "fields": {
        "counts": {
          "constraints": [
            "false reattaches as a viewer; omitted keeps the counts choice."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ReattachViewResult"
    }
  },
  "record-notification-delivery": {
    "request": {
      "additional_properties": false,
      "fields": {
        "desktop": {
          "description": "shown or suppressed.",
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "notification": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "reason": {
          "default": null,
          "description": "Why: viewed, typing, muted, quiet-hours, desktop-never, app-active, poster-no-banner, permission-denied, incognito, digest.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "register-browser-provider": {
    "request": {
      "additional_properties": false,
      "fields": {
        "authentication": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "BrowserProviderAuthentication"
          }
        },
        "bearer_token": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "endpoint": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "hosting": {
          "capability": "browser-provider-native-hosting-v1",
          "constraints": [
            "\"native\": the provider presents each page in its own native view. The daemon never sends a geometry Emulation.setDeviceMetricsOverride, never activates a target to recover stalled frames, and screencasts a target only while a frame viewer is attached. Absent or \"daemon\" keeps the original contract: the daemon sizes and screencasts every attached target."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "BrowserProviderHosting"
          }
        },
        "provider_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "targets": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "BrowserProviderTarget"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "BrowserProviderSnapshot"
    }
  },
  "release-attached-view-size": {
    "request": {
      "additional_properties": false,
      "fields": {
        "lease": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "view": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Relay sub-view name; exactly one of lease or view."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "AttachedViewOutcomeResult"
    }
  },
  "release-surface-size": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "release-workspace-names": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ReleaseWorkspaceNamesResult"
    }
  },
  "reload-config": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "path": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "reloaded": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "literal",
            "value": true
          }
        }
      },
      "kind": "object"
    }
  },
  "remote-host-app": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "RemoteHostAppResult"
    }
  },
  "remote-host-call": {
    "request": {
      "additional_properties": false,
      "fields": {
        "method": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "params": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "remote-host-config": {
    "request": {
      "additional_properties": false,
      "fields": {
        "app_permissions": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "RemoteHostAppPermissions"
          }
        },
        "computer_use": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "headless": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "screen_sharing": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "remote-host-status": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "remote-terminal-snapshot": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "remove-screens-from-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "screens": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "remove-tabs-from-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surfaces": {
          "aliases": [
            "tabs"
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "TabRef"
            },
            "kind": "array"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "groups": {
          "description": "Ids of the groups the tabs left.",
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "surfaces": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "rename-pane": {
    "request": {
      "additional_properties": false,
      "fields": {
        "name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "rename-provider-managed-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "workspace and key must identify the same live provider-managed workspace."
      ],
      "fields": {
        "authority": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "constraints": [
            {
              "max_utf8_bytes": 1024
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ProviderWorkspaceMutationResult"
    }
  },
  "rename-screen": {
    "request": {
      "additional_properties": false,
      "fields": {
        "name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "screen": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "rename-surface": {
    "request": {
      "additional_properties": false,
      "fields": {
        "name": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "rename-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "At least one of workspace and key must be supplied; both must identify the same workspace when supplied.",
        "origin and mutation_id are either both present or both absent.",
        "source auto requires expected_generation and expected_name_revision unless release is true.",
        "release requires source auto."
      ],
      "fields": {
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_name_revision": {
          "capability": "workspace-name-source-v1",
          "constraints": [
            {
              "format": "decimal uint64"
            }
          ],
          "default": null,
          "description": "The workspace name_revision the caller read; a rename since then fails.",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "key": {
          "capability": "workspace-registry-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "constraints": [
            {
              "max_utf8_bytes": 1024
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "release": {
          "capability": "workspace-name-source-v1",
          "default": false,
          "description": "With source auto, hand the current name back to the automatic namer; name must equal the current name and no expected_name_revision is needed.",
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "source": {
          "capability": "workspace-name-source-v1",
          "default": null,
          "description": "Who chose the name; absent is user. An automatic name never replaces a user name and needs expected_generation and expected_name_revision.",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "NameSource"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "WorkspaceMutationResult"
    }
  },
  "reopen-saved-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "saved": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "reopen-saved-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "PaneRef"
          }
        },
        "saved": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "report-agent": {
    "request": {
      "additional_properties": false,
      "fields": {
        "session": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "source": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "AgentReportSource"
          }
        },
        "state": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "AgentState"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ReportAgentResult"
    }
  },
  "report-focus": {
    "request": {
      "additional_properties": false,
      "fields": {
        "client_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "tab": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "resize-attached-view": {
    "request": {
      "additional_properties": false,
      "fields": {
        "cols": {
          "constraints": [
            {
              "clamped_maximum": 10000,
              "clamped_minimum": 1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "identity": {
          "capability": "shared-sizing-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "SizingIdentity"
          }
        },
        "lease": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "constraints": [
            {
              "clamped_maximum": 10000,
              "clamped_minimum": 1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "view": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Relay sub-view name, 1-128 printable characters; exactly one of lease or view."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "view_cell_height": {
          "capability": "terminal-cell-pixels-v1",
          "constraints": [
            "Positive cell height in backing pixels. Send view_cell_width and view_cell_height together."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "view_cell_width": {
          "capability": "terminal-cell-pixels-v1",
          "constraints": [
            "Positive cell width in backing pixels. Send view_cell_width and view_cell_height together."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "AttachedViewResizeResult"
    }
  },
  "resize-surface": {
    "request": {
      "additional_properties": false,
      "fields": {
        "cols": {
          "constraints": [
            {
              "clamped_maximum": 10000,
              "clamped_minimum": 1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "rows": {
          "constraints": [
            {
              "clamped_maximum": 10000,
              "clamped_minimum": 1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ResizeSurfaceResult"
    }
  },
  "resolve-terminal": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of terminal_id or tab is present; tab needs capability terminal-by-tab-v1."
      ],
      "fields": {
        "tab": {
          "capability": "terminal-by-tab-v1",
          "constraints": [
            {
              "format": "public tab resource id (tab_resource_id); needs capability terminal-by-tab-v1",
              "pattern": "^tab_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes) or public term_ resource id",
              "pattern": "^(term_)?[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ResolveTerminalResult"
    }
  },
  "restart-tab": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "aliases": [
            "tab"
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "TabRef"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "run": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of argv and command must be supplied.",
        "pane and new_workspace:true are mutually exclusive.",
        "key is valid only with new_workspace:true.",
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "argv": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array",
            "min_items": 1
          }
        },
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "command": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "cwd": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "new_workspace": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "RunResult"
    }
  },
  "save-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "save-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "saved": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    }
  },
  "scroll-surface": {
    "request": {
      "additional_properties": false,
      "fields": {
        "delta": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "int64"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "select-screen": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "When both index and delta are supplied, index wins."
      ],
      "fields": {
        "delta": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "int64"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "select-tab": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "When both index and delta are supplied, index wins."
      ],
      "fields": {
        "delta": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "int64"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "select-workspace": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "When both index and delta are supplied, index wins."
      ],
      "fields": {
        "delta": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "int64"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "send": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "When both are present, UTF-8 text bytes precede decoded bytes.",
        "Exactly one of surface and terminal_id; terminal_id (terminal-input-while-creating-v1) is the host terminal id, also of a terminal still being created, and has the semantics of terminal.input.write.",
        "expect_foreground (send-expect-foreground-v1) needs surface: the write happens only while the surface's foreground executable equals it, else the request fails with nothing written.",
        "expect_agent and submit (send-expect-agent-v1) need surface: with expect_agent the write happens only while the agent of the surface's own terminal is idle in expect_agent.session (required), else the request fails with 'agent not waiting' and nothing written; submit writes Return after the payload in the same request.",
        "input_id (send-input-id-v1) is a client-chosen string of 1 to 128 UTF-8 bytes. A repeat of an accepted id within the terminal's deduplication window writes nothing and succeeds with duplicate:true."
      ],
      "fields": {
        "bytes": {
          "constraints": [
            {
              "encoding": "standard base64"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Base64"
          }
        },
        "expect_agent": {
          "capability": "send-expect-agent-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "SendExpectAgent"
          }
        },
        "expect_foreground": {
          "capability": "send-expect-foreground-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "flow": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "input_id": {
          "capability": "send-input-id-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "paste": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "submit": {
          "capability": "send-expect-agent-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "terminal_id": {
          "capability": "terminal-input-while-creating-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "text": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "duplicate": {
          "capability": "send-input-id-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "queued": {
          "capability": "terminal-input-while-creating-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "send-key": {
    "request": {
      "additional_properties": false,
      "fields": {
        "keys": {
          "constraints": [
            {
              "syntax": "lowercase modifier+key chords"
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array",
            "min_items": 1
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "server-stats": {
    "request": {
      "additional_properties": false,
      "fields": {
        "include": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "restore_progress": {
          "constraints": [
            "While the owner restores its session: refused at once with error_code server.restoring and error_details {lifecycle_ready: false, restore}, instead of held until the restore ends. A ready owner ignores it."
          ],
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ServerStatsResult"
    }
  },
  "set-attach-visibility": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "visible": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": false,
      "fields": {
        "viewers": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    }
  },
  "set-cell-pixels": {
    "request": {
      "additional_properties": false,
      "fields": {
        "height_px": {
          "constraints": [
            {
              "clamped_minimum": 1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "width_px": {
          "constraints": [
            {
              "clamped_minimum": 1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetCellPixelsResult"
    }
  },
  "set-client-info": {
    "request": {
      "additional_properties": false,
      "fields": {
        "api_revision": {
          "constraints": [
            "The API revision the client reads and writes. An older revision within the daemon's range is translated both ways by the daemon; a newer client translates for itself; an older one than min_api_revision is refused. Absent: revision 12."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "api_version": {
          "constraints": [
            "A dated API version, YYYY-MM-DD (for example 2026-11-24). The daemon serves the newest revision dated on or before it and answers with api_version and api_revision; a date before min_api_version is refused; with api_revision too, both must name the same revision. Absent: unchanged behaviour. Promise: cmux-tui/spec/api-versioning.md."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "capabilities": {
          "constraints": [
            "Advertises additive client capabilities for this connection."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "device_id": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Stable per-install device id; tells two devices of one user apart."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "device_kind": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "mac, iphone, ipad, tui, browser, linux, windows; anything else is unknown; defaults to kind."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "device_name": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Shared sizing identity."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "display_name": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Shared sizing identity; defaults to name."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "install": {
          "constraints": [
            "How the client was installed (npm, pypi, app, other), so a refusal names its exact update command."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "kind": {
          "constraints": [
            "Control characters become spaces; at most 64 Unicode characters are retained."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "constraints": [
            "Control characters become spaces; at most 64 Unicode characters are retained."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "remote": {
          "capability": "host-size-policy-v1",
          "constraints": [
            "A remote device's spliced lane (cmux-mobile-host sets it); never one of this host's own views. Sticky: false never clears it."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "user_id": {
          "capability": "shared-sizing-v1",
          "constraints": [
            "Shared sizing identity asserted by the client; not verified."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "version": {
          "constraints": [
            "The client's release (`cmux --version`), named in refusals and logs."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetClientInfoResult"
    }
  },
  "set-client-sizing": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "exclusive:true requires client and enabled:true.",
        "Omitting client is valid only with enabled:true and restores all clients for the surface."
      ],
      "fields": {
        "client": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "enabled": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "exclusive": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "set-column-dock": {
    "request": {
      "additional_properties": false,
      "fields": {
        "dock": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "edge": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "mode": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "permanent": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pinned": {
          "capability": "pinned-dock-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "role": {
          "capability": "dock-column-role-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-default-colors": {
    "request": {
      "additional_properties": false,
      "fields": {
        "bg": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ColorHex"
          }
        },
        "complete": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "cursor": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "ref",
            "name": "ColorHex"
          }
        },
        "cursor_blink": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "cursor_style": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "ref",
            "name": "CursorStyle"
          }
        },
        "fg": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "ColorHex"
          }
        },
        "palette": {
          "constraints": [
            "Decimal string keys are palette indexes 0 through 255."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "map",
            "values": {
              "kind": "ref",
              "name": "ColorHex"
            }
          }
        },
        "selection_bg": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "ref",
            "name": "ColorHex"
          }
        },
        "selection_fg": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "ref",
            "name": "ColorHex"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "set-divider-visible": {
    "request": {
      "additional_properties": false,
      "fields": {
        "split": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "visible": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "set-frontend-browser-history": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "history is a JSON object or null; null clears the stored history.",
        "Serialized history must be at most 65536 bytes."
      ],
      "fields": {
        "history": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-host-size-policy": {
    "request": {
      "additional_properties": false,
      "fields": {
        "policy": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "HostSizePolicyRequest"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetHostSizePolicyResult"
    }
  },
  "set-layout-sizes": {
    "request": {
      "additional_properties": false,
      "fields": {
        "expected_layout_revision": {
          "capability": "layout-revision-fence-v1",
          "default": null,
          "description": "Optimistic concurrency fence: rejects the write with stale-layout-revision if the screen's layout_revision has advanced.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "transaction": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "values": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "LayoutSizeValue"
            },
            "kind": "array",
            "max_items": 64,
            "min_items": 1
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "set-personal-terminal": {
    "request": {
      "additional_properties": false,
      "fields": {
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "theme": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-personal-workspace": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "index": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "remote_localhost": {
          "capability": "personal-remote-localhost-v1",
          "constraints": [
            "The workspace's own remote-localhost choice; null follows the app's browser.remoteLocalhost setting."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "theme": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-profile-follows": {
    "request": {
      "additional_properties": false,
      "fields": {
        "profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "session_ids": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-ratio": {
    "request": {
      "additional_properties": false,
      "fields": {
        "dir": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "SplitDirection"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "ratio": {
          "constraints": [
            {
              "clamped_maximum": 0.95,
              "clamped_minimum": 0.05
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "set-row-heights": {
    "request": {
      "additional_properties": false,
      "fields": {
        "column": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "expected_layout_revision": {
          "capability": "layout-revision-fence-v1",
          "default": null,
          "description": "Optimistic concurrency fence: rejects the write with stale-layout-revision if the screen's layout_revision has advanced.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "fit": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "heights": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "RowHeight"
            },
            "kind": "array"
          }
        },
        "transaction": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-screen-metadata": {
    "request": {
      "additional_properties": false,
      "fields": {
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "icon": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "screen": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-screen-pinned": {
    "request": {
      "additional_properties": false,
      "fields": {
        "pinned": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "screen": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-session-icon": {
    "request": {
      "additional_properties": false,
      "fields": {
        "icon": {
          "description": "An icon value sets the session's (machine's) icon; null clears it.",
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-size-counts": {
    "request": {
      "additional_properties": false,
      "fields": {
        "client": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "counts": {
          "constraints": [
            "null clears the override."
          ],
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "lease": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "participant": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "view": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetSizeCountsResult"
    }
  },
  "set-size-policy": {
    "request": {
      "additional_properties": false,
      "fields": {
        "policy": {
          "constraints": [
            "null or omitted clears the override or workspace default."
          ],
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "SizePolicy"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetSizePolicyResult"
    }
  },
  "set-split-ratio": {
    "request": {
      "additional_properties": false,
      "fields": {
        "expected_layout_revision": {
          "capability": "layout-revision-fence-v1",
          "default": null,
          "description": "Optimistic concurrency fence: rejects the write with stale-layout-revision if the screen's layout_revision has advanced.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "ratio": {
          "constraints": [
            {
              "clamped_maximum": 0.95,
              "clamped_minimum": 0.05
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        },
        "split": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "capability": "layout-undo-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "set-tab-pinned": {
    "request": {
      "additional_properties": false,
      "fields": {
        "pinned": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-terminal-command-history": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "retention_days is 1 to 3650; when absent the stored retention (default 30) is kept."
      ],
      "fields": {
        "enabled": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "retention_days": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalCommandHistoryResult"
    }
  },
  "set-terminal-idle-policy": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of surface or terminal_id is present.",
        "A missing or null idle_close_seconds clears the policy, so the terminal is never closed for idleness."
      ],
      "fields": {
        "idle_close_seconds": {
          "constraints": [
            {
              "maximum": 315360000,
              "minimum": 1
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "terminal_id": {
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes) or public term_ resource id",
              "pattern": "^(term_)?[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetTerminalIdlePolicyResult"
    }
  },
  "set-terminal-keep": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of surface or terminal_id is present."
      ],
      "fields": {
        "keep": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "terminal_id": {
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes) or public term_ resource id",
              "pattern": "^(term_)?[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetTerminalKeepResult"
    }
  },
  "set-terminal-tail-pin": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of surface or terminal is present."
      ],
      "fields": {
        "pinned": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "terminal": {
          "constraints": [
            {
              "format": "public term_ resource id",
              "pattern": "^term_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SetTerminalTailPinResult"
    }
  },
  "set-viewport-pane-width": {
    "request": {
      "additional_properties": false,
      "fields": {
        "expected_layout_revision": {
          "capability": "layout-revision-fence-v1",
          "default": null,
          "description": "Optimistic concurrency fence: rejects the write with stale-layout-revision if the screen's layout_revision has advanced.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "transaction": {
          "capability": "layout-undo-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "width": {
          "constraints": [
            {
              "maximum": 1.0,
              "minimum": 0.1
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "float32"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ViewportPaneWidthResult"
    }
  },
  "set-window-title": {
    "request": {
      "additional_properties": false,
      "fields": {
        "title": {
          "constraints": [
            "C0 controls are sanitized before OSC output."
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "set-workspace-label": {
    "request": {
      "additional_properties": false,
      "fields": {
        "key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "label": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "set-workspace-metadata": {
    "request": {
      "additional_properties": false,
      "fields": {
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_generation": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "expected_revision": {
          "aliases": [
            "expected_terminal_revision"
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "icon": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "keep_awake": {
          "capability": "workspace-keep-awake-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "marked_unread": {
          "capability": "notification-mark-unread-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "pinned": {
          "capability": "workspace-pin-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "title": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "shell-read": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after": {
          "default": 0,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "run": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "wait_ms": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "shell-run": {
    "request": {
      "additional_properties": false,
      "fields": {
        "command": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "cwd": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "run": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "scope": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "shell-stop": {
    "request": {
      "additional_properties": false,
      "fields": {
        "run": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "shutdown-daemon": {
    "request": {
      "additional_properties": false,
      "fields": {
        "end_terminals": {
          "capability": "terminal-reap-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "force": {
          "capability": "daemon-handoff-force-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 10,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "generation": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "hand_listener_to": {
          "capability": "daemon-takeover-v1",
          "constraints": [
            "A replacement owner's private side socket path, next to the session socket: once the handoff commits, the daemon hands its listening socket there instead of closing it, so the socket file never goes missing (RFD 0082 path 4). An older daemon ignores the field. Clients must require daemon-takeover-v1 before sending it."
          ],
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "if_idle": {
          "capability": "daemon-stop-if-idle-v1",
          "constraints": [
            "Stop only while no other client is connected and no terminal is launching, adopting or running; otherwise refuse with error_code daemon_busy, error_details {clients:[{client,name,kind}],terminals}, and keep serving. Checked under the handoff reservation, which refuses new clients, so none can start work between the check and the stop."
          ],
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "keep_layout": {
          "capability": "end-terminals-keep-layout-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pid": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint32"
          }
        },
        "restart": {
          "constraints": [
            "true when a replacement daemon follows (`server restart`), false when the session stops (`server stop`). The daemon repeats it as `restart` on the daemon-shutdown event; omit it (or send null) when unknown."
          ],
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ShutdownDaemonResult"
    }
  },
  "sidebar-plugin": {
    "request": {
      "additional_properties": false,
      "fields": {
        "cols": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "relaunch": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "rows": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SidebarPluginResult"
    }
  },
  "snapshot-request": {
    "request": {
      "additional_properties": false,
      "fields": {
        "have": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "SnapshotRequestHave"
          }
        },
        "reason": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "request_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "SnapshotRequestResult"
    }
  },
  "split": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "cols and rows affect sizing only when both are present."
      ],
      "fields": {
        "around": {
          "capability": "split-around-v1",
          "default": null,
          "description": "The split the new split wraps whole (the new pane after it, as wide or tall as the whole subtree): inserting a pane at a divider. pane must be that split's last pane and dir right or down.",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "before": {
          "capability": "split-before-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "cols": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "cwd": {
          "capability": "terminal-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "dir": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "SplitDirection"
          }
        },
        "env": {
          "capability": "terminal-env-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "map",
            "values": {
              "kind": "scalar",
              "name": "string"
            }
          }
        },
        "keep": {
          "capability": "terminal-reap-v1",
          "default": false,
          "nullable": false,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "kind": {
          "capability": "pane-browser-kind-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "ref",
            "name": "PaneKind"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "pane_id": {
          "capability": "split-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public pane id",
              "pattern": "^pane_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "rows": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint16"
          }
        },
        "shell_args": {
          "capability": "terminal-shell-args-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        },
        "sizing": {
          "capability": "split-sizing-policy-v1",
          "default": null,
          "description": "Atomic split sizing policy applied in the same layout commit (even or halve).",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "SplitSizingPolicy"
          }
        },
        "split_id": {
          "capability": "split-client-split-id-v1",
          "constraints": [
            {
              "format": "client-minted public split id",
              "pattern": "^split_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "tab_id": {
          "capability": "split-client-keys-v1",
          "constraints": [
            {
              "format": "client-minted public tab id",
              "pattern": "^tab_[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "terminal_id": {
          "capability": "terminal-placement-env-v1",
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes)",
              "pattern": "^[0-9a-f]{12}4[0-9a-f]{3}[89ab][0-9a-f]{15}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "capability": "pane-browser-kind-v1",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "PaneSurfaceResult"
    }
  },
  "subscribe": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "capability": "surface-subscribe-filter",
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 9,
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "tree_events": {
          "default": "coarse",
          "nullable": true,
          "presence": "optional",
          "since": 7,
          "type": {
            "kind": "enum",
            "values": [
              "coarse",
              "deltas"
            ]
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "subscribe-activity": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ActivitySubscribeResult"
    }
  },
  "swap-pane": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of dir and target must be supplied."
      ],
      "fields": {
        "dir": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "PaneDirection"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "target": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "EmptyResult"
    }
  },
  "terminal-clipboard-reply": {
    "request": {
      "additional_properties": false,
      "fields": {
        "request_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "text": {
          "constraints": [
            "Absent or null refuses the read. Text over 1 MiB (UTF-8 bytes) is refused."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalClipboardReplyResult"
    }
  },
  "terminal-clipboard-subscribe": {
    "request": {
      "additional_properties": false,
      "fields": {
        "terminal_ids": {
          "constraints": [
            "At most 256 terminal public ids; each must be a valid term_ id. A new subscription replaces the connection's previous set."
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalClipboardSubscribeResult"
    }
  },
  "terminal-command-context": {
    "request": {
      "additional_properties": false,
      "fields": {
        "intent": {
          "default": "context",
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "TerminalCommandContextIntent"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalCommandContextResult"
    }
  },
  "terminal-events": {
    "request": {
      "additional_properties": false,
      "fields": {
        "after_revision": {
          "default": 0,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalEventsResult"
    }
  },
  "terminal-find": {
    "request": {
      "additional_properties": false,
      "fields": {
        "before": {
          "description": "Marker the page ends above (exclusive): the previous page's next_before.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "case_sensitive": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "epoch": {
          "description": "The previous page's epoch; a different one restarts at the bottom.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "max_matches": {
          "constraints": [
            {
              "maximum": 10000,
              "minimum": 1
            }
          ],
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "page_rows": {
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "query": {
          "description": "Empty matches nothing.",
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "regex": {
          "description": "query is a Rust regex pattern, not a literal.",
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "whole_word": {
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "terminal-history": {
    "request": {
      "additional_properties": false,
      "fields": {
        "before": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "marker_epoch": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "max_bytes": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalHistoryPagesResult"
    }
  },
  "terminal-last-command": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of surface or terminal_id is present."
      ],
      "fields": {
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "terminal_id": {
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes) or public term_ resource id",
              "pattern": "^(term_)?[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalLastCommandResult"
    }
  },
  "terminal-ports": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalPortsResult"
    }
  },
  "terminal-read-range": {
    "request": {
      "additional_properties": false,
      "fields": {
        "format": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "from": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "RowMarkerPoint"
          }
        },
        "marker_epoch": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "max_bytes": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "to": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "RowMarkerPoint"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalReadRangeResult"
    }
  },
  "terminal-resources": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surfaces": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalResourcesResult"
    }
  },
  "terminal-resume-command": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "Exactly one of surface or terminal_id is present."
      ],
      "fields": {
        "command": {
          "constraints": [
            {
              "format": "one line of 1-4096 bytes without control characters, trimmed; absent reads, null clears"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "terminal_id": {
          "constraints": [
            {
              "format": "terminal host id (UUIDv4 hex without dashes) or public term_ resource id",
              "pattern": "^(term_)?[0-9a-f]{32}$"
            }
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TerminalResumeCommandResult"
    }
  },
  "undo-layout": {
    "request": {
      "additional_properties": false,
      "constraints": [
        "confirm_close requires the exact preview revision."
      ],
      "fields": {
        "confirm_close": {
          "default": false,
          "nullable": false,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "pane": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "revision": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "LayoutUndoResult"
    }
  },
  "ungroup-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "ungroup-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surfaces": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "ref",
              "name": "Id"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    }
  },
  "unpin-workspace": {
    "request": {
      "additional_properties": false,
      "fields": {
        "session_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "workspace_key": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "unregister-browser-provider": {
    "request": {
      "additional_properties": false,
      "fields": {},
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "BrowserProviderUnregisterResult"
    }
  },
  "unsave-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "unsave-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "additional_properties": true,
      "fields": {
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "unsaved": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        }
      },
      "kind": "object"
    }
  },
  "update-bookmark": {
    "request": {
      "additional_properties": false,
      "fields": {
        "bookmark": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "favicon_key": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "icon": {
          "capability": "bookmark-icon-v1",
          "default": null,
          "description": "Folders only; null clears. Refused on a url node.",
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "last_used_ms": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        },
        "mutation_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "title": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "BookmarkChangeResult"
    }
  },
  "update-browser-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "icon": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "proxy": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "update-frontend-browser-tab": {
    "request": {
      "additional_properties": false,
      "fields": {
        "engine": {
          "default": null,
          "description": "frontend-browser-tab-engine-v1: move the tab to this engine in place, \"webkit\" or \"cef\"; the tab keeps its id, place, URL and profile.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "favicon_url": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "owner": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "profile_id": {
          "default": null,
          "description": "Move the frontend browser tab to this browser profile; null clears its profile.",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "title": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "update-personal-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "collapsed": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "profile": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "update-profile": {
    "request": {
      "additional_properties": false,
      "fields": {
        "browser_profile_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "default_session_id": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "defaults": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "icon": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "profile": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "theme": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "update-remote-terminal-tab": {
    "request": {
      "additional_properties": false,
      "fields": {
        "session_name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "snapshot": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "title": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "update-screen-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "collapsed": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "icon": {
          "capability": "screen-group-icon-v1",
          "constraints": [
            "The group's icon: one emoji, an SF Symbol name, or a stored image:sha256-<hex> or svg:sha256-<hex> asset; null clears it, absent keeps it."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "update-tab-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "collapsed": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "icon": {
          "capability": "tab-group-icon-v1",
          "constraints": [
            "The group's icon: one emoji, an SF Symbol name, or a stored image:sha256-<hex> or svg:sha256-<hex> asset; null clears it, absent keeps it."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "since": 12,
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "TabGroupOutcome"
    }
  },
  "update-workspace-group": {
    "request": {
      "additional_properties": false,
      "fields": {
        "collapsed": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "color": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "group": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "name": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "url-open": {
    "request": {
      "additional_properties": false,
      "fields": {
        "terminal_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "url": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "GuestUrlOpenResult"
    }
  },
  "url-open-claim": {
    "request": {
      "additional_properties": false,
      "fields": {
        "request_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "GuestUrlClaimResult"
    }
  },
  "url-open-result": {
    "request": {
      "additional_properties": false,
      "fields": {
        "opened": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "boolean"
          }
        },
        "request_id": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "GuestUrlAcknowledgeResult"
    }
  },
  "url-open-subscribe": {
    "request": {
      "additional_properties": false,
      "fields": {
        "terminal_ids": {
          "nullable": false,
          "presence": "required",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "GuestUrlSubscribeResult"
    }
  },
  "vault-env": {
    "request": {
      "additional_properties": false,
      "fields": {
        "access_token": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "action": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "params": {
          "nullable": true,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "JsonValue"
          }
        },
        "platform_origin": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "vt-state": {
    "request": {
      "additional_properties": false,
      "fields": {
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "VtStateResult"
    }
  },
  "wait-for": {
    "request": {
      "additional_properties": false,
      "fields": {
        "pattern": {
          "constraints": [
            {
              "syntax": "Rust regex"
            }
          ],
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "surface": {
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        },
        "timeout_ms": {
          "description": "Zero performs one immediate check.",
          "nullable": false,
          "presence": "required",
          "type": {
            "kind": "scalar",
            "name": "uint64"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "WaitForResult"
    }
  },
  "ws-listen": {
    "request": {
      "additional_properties": false,
      "fields": {
        "allow_origin": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "scalar",
            "name": "string"
          }
        },
        "allow_origins": {
          "constraints": [
            "The page origins the listener admits besides its own (capability ws-listen-origins-v1), joined with allow_origin."
          ],
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "items": {
              "kind": "scalar",
              "name": "string"
            },
            "kind": "array"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "JsonValue"
    }
  },
  "zoom-pane": {
    "request": {
      "additional_properties": false,
      "fields": {
        "mode": {
          "default": "toggle",
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "enum",
            "values": [
              "toggle",
              "on",
              "off"
            ]
          }
        },
        "pane": {
          "default": null,
          "nullable": true,
          "presence": "optional",
          "type": {
            "kind": "ref",
            "name": "Id"
          }
        }
      },
      "kind": "object"
    },
    "result": {
      "kind": "ref",
      "name": "ZoomPaneResult"
    }
  }
};
export const EVENT_SCHEMAS: Readonly<Record<string, TypeSchema>> = {
  "activity-changed": {
    "additional_properties": false,
    "fields": {
      "activity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ActivitySnapshot"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "activity-changed"
        }
      }
    },
    "kind": "object"
  },
  "agent-changed": {
    "additional_properties": false,
    "fields": {
      "agent": {
        "description": "Adapter identity when the producer knows it; absent from protocol-11 event senders and null when no adapter was identified.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "agent_session_id": {
        "description": "The harness's own session id that the agent's hooks reported (`claude`, `codex` session ids), checked to `[A-Za-z0-9._:-]` and at most 256 bytes; null when no hook reported one or it isn't portable (a session-less adapter's local token). Hook reports keep `session` for a human label, so clients find a terminal's agent session by this.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "agent-changed"
        }
      },
      "last_prompt": {
        "description": "The terminal agent's last prompt (at most 200 characters), kept in daemon memory only: never journaled or persisted; null when none since the agent started or the daemon restarted.",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "session": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "since_ms": {
        "description": "When the agent entered `state` (Unix ms). A report that keeps the state keeps it; after a daemon restart it is the last report's time. Absent from older senders: use `updated_at_ms`.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "source": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "AgentSource"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "AgentState"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "terminal_id": {
        "description": "The terminal's public id (`term_…`). The record's `surface` is the terminal's first tab placement; a client finds every tab that shows the terminal by this id, whatever surface a restore or a reopen gave the tab.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "updated_at_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "agent-cli-frame": {
    "additional_properties": false,
    "fields": {
      "base": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "cursor_visible": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "cursor_x": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "cursor_y": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "data": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "agent-cli-frame"
        }
      },
      "frame": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "stream": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "agent-cli-lean": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "agent-cli-lean"
        }
      },
      "f": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "agent-inventory-changed": {
    "additional_properties": false,
    "constraints": [
      "Targeted only to the trusted native control connection that enabled this owner watch; match machine, watch_id and captured control generation before acting. No rows, selectors, commands or job outcomes."
    ],
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "agent-inventory-changed"
        }
      },
      "machine": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "watch_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "agent-inventory-watch-ended": {
    "additional_properties": false,
    "constraints": [
      "Targeted only to the trusted native control connection that enabled this owner watch; match machine, watch_id and captured control generation before acting. No rows, selectors, commands or job outcomes."
    ],
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "agent-inventory-watch-ended"
        }
      },
      "machine": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "reason": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "watch_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "agent-presence-changed": {
    "additional_properties": false,
    "fields": {
      "activity": {
        "description": "What the agent is doing now; null clears the surface's presence and every other field is then null.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "AgentPresenceActivity"
        }
      },
      "agent": {
        "description": "Adapter identity (claude, codex, ...).",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "agent-presence-changed"
        }
      },
      "line": {
        "description": "The 1-based line the tool call targets, when the tool input names one.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "path": {
        "description": "The file the tool call targets, when the tool input names one.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "session": {
        "description": "The agent's portable session id, a stable identity for colour.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "tool": {
        "description": "The native tool name of the current or last tool call.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "updated_at_ms": {
        "description": "When the hook observed the event; null on clear.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "agent-session-share-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "agent-session-share-changed"
        }
      },
      "session": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "apps-cloud-machine": {
    "additional_properties": false,
    "constraints": [
      "Targeted only to the verified app connection whose apps-machine-state-watch names this machine; nothing is sent after that connection's list replaces or drops it. record (kind record only) is the platform's machine record. No bearer or raw frame."
    ],
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "apps-cloud-machine"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "record",
            "live",
            "lost"
          ]
        }
      },
      "machine": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "record": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      }
    },
    "kind": "object"
  },
  "bell": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "bell"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "bookmarks-changed": {
    "additional_properties": false,
    "fields": {
      "bookmarks_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "browser_profile_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "bookmarks-changed"
        }
      }
    },
    "kind": "object"
  },
  "browser-state": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "error": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "browser-state"
        }
      },
      "frame": {
        "description": "The initial browser-state includes the latest frame when one exists; later state updates omit it.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "BrowserFrame"
        }
      },
      "frames_stalled": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "status": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "starting",
            "live",
            "failed"
          ]
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "chief-changed": {
    "additional_properties": false,
    "fields": {
      "change": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "created",
            "updated",
            "deleted"
          ]
        }
      },
      "chief": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "chief-changed"
        }
      }
    },
    "kind": "object"
  },
  "client-attached": {
    "additional_properties": false,
    "fields": {
      "client": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "client-attached"
        }
      },
      "kind": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "transport": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "unix",
            "ws"
          ]
        }
      }
    },
    "kind": "object"
  },
  "client-changed": {
    "additional_properties": false,
    "fields": {
      "client": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "client-changed"
        }
      },
      "kind": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "name": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "client-detached": {
    "additional_properties": false,
    "fields": {
      "client": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "client-detached"
        }
      }
    },
    "kind": "object"
  },
  "client-disconnected-by": {
    "additional_properties": false,
    "fields": {
      "by": {
        "constraints": [
          "The participant that disconnected this client. Absent when the request named nobody."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "SizeDetachActor"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "client-disconnected-by"
        }
      }
    },
    "kind": "object"
  },
  "client-list-invalidated": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "client-list-invalidated"
        }
      }
    },
    "kind": "object"
  },
  "cloud-conversation-changed": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "change": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-conversation-changed"
        }
      },
      "rev": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "transaction": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "cloud-conversation-live": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-conversation-live"
        }
      },
      "frame": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      }
    },
    "kind": "object"
  },
  "cloud-conversation-presence": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-conversation-presence"
        }
      },
      "participants": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "CloudConversationPresenceParticipant"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "cloud-conversation-resynced": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-conversation-resynced"
        }
      },
      "messages": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "rev": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "summary": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      }
    },
    "kind": "object"
  },
  "cloud-conversation-run-changed": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-conversation-run-changed"
        }
      },
      "run": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "steps": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "JsonValue"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "cloud-conversation-typing": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-conversation-typing"
        }
      },
      "on": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "cloud-host-replica-needed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-host-replica-needed"
        }
      },
      "expires_at": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "reason": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "cloud-inbox-changed": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "entries": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-inbox-changed"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "transaction": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "cloud-inbox-reset": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-inbox-reset"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "cloud-mux-resynced": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-mux-resynced"
        }
      },
      "pending": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "cloud-mux-wake": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-mux-wake"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "wakes": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      }
    },
    "kind": "object"
  },
  "cloud-session-needed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-session-needed"
        }
      },
      "expires_at": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "reason": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "cloud-subscription-state": {
    "additional_properties": false,
    "fields": {
      "account": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "conversation": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "cloud-subscription-state"
        }
      },
      "reason": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "scope": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "colors-changed": {
    "additional_properties": false,
    "fields": {
      "bg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "cursor": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "cursor_blink": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "cursor_style": {
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "CursorStyle"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "colors-changed"
        }
      },
      "fg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "overrides": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "TerminalColorOverrides"
        }
      },
      "palette": {
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "map",
          "values": {
            "kind": "ref",
            "name": "ColorHex"
          }
        }
      },
      "selection_bg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "selection_fg": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "config-reload-requested": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "config-reload-requested"
        }
      }
    },
    "kind": "object"
  },
  "conversation-changed": {
    "additional_properties": false,
    "fields": {
      "change": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "conversation-changed"
        }
      },
      "rev": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "transaction": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "conversation-draft": {
    "additional_properties": false,
    "fields": {
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "conversation-draft"
        }
      },
      "item": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "conversation-inbox-changed": {
    "additional_properties": false,
    "fields": {
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "conversation-inbox-changed"
        }
      },
      "marked_unread": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "pin_position": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pinned": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "conversation-live": {
    "additional_properties": false,
    "fields": {
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "conversation-live"
        }
      },
      "frame": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      }
    },
    "kind": "object"
  },
  "conversation-run-changed": {
    "additional_properties": false,
    "fields": {
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "conversation-run-changed"
        }
      },
      "run": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "steps": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "JsonValue"
          },
          "kind": "array"
        }
      }
    },
    "kind": "object"
  },
  "conversation-scheduled-changed": {
    "additional_properties": false,
    "fields": {
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "conversation-scheduled-changed"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "removed": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "scheduled": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      }
    },
    "kind": "object"
  },
  "conversation-typing": {
    "additional_properties": false,
    "fields": {
      "conversation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "conversation-typing"
        }
      },
      "on": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "daemon-shutdown": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "daemon-shutdown"
        }
      },
      "restart": {
        "capability": "daemon-shutdown-restart-v1",
        "constraints": [
          "The restart the shutdown-daemon requester sent: true when a replacement daemon follows, false when the session stops. Sent only to a client that negotiated daemon-shutdown-restart-v1 in set-client-info, and absent when the requester did not say (session.shutdown, an older CLI)."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      }
    },
    "kind": "object"
  },
  "detached": {
    "additional_properties": false,
    "fields": {
      "by": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "SizeDetachActor"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "detached"
        }
      },
      "reason": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "DetachReason"
        }
      },
      "scope": {
        "constraints": [
          "\"view\" when only the client's own view was detached; the connection stays."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "view": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "device-setup-step": {
    "additional_properties": false,
    "fields": {
      "detail": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "device": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "device-setup-step"
        }
      },
      "fix": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "step": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "empty": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "empty"
        }
      }
    },
    "kind": "object"
  },
  "feed-reports-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "feed-reports-changed"
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "feed-view-changed": {
    "additional_properties": false,
    "fields": {
      "changed": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "feed-view-changed"
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "frame": {
    "additional_properties": false,
    "fields": {
      "data": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "frame"
        }
      },
      "height": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "seq": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "width": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      }
    },
    "kind": "object"
  },
  "frontend-projection-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "frontend-projection-changed"
        }
      },
      "frontend": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "mutation_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "projection_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "scope": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "subject_key": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "graphics-status": {
    "additional_properties": false,
    "constraints": [
      "kitty-image-budget-worker-start-failed carries error.",
      "kitty-image-budget-update-failed carries retry_exhausted and summary.",
      "cell-pixel-update-retries-exhausted carries attempts, remaining, cell_width, and cell_height."
    ],
    "fields": {
      "attempts": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "cell_height": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "cell_width": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "error": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "graphics-status"
        }
      },
      "kind": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "kitty-image-budget-worker-start-failed",
            "kitty-image-budget-update-failed",
            "cell-pixel-update-retries-exhausted"
          ]
        }
      },
      "remaining": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "retry_exhausted": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "summary": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "history-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "history-changed"
        }
      },
      "kinds": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "keybindings-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "keybindings-changed"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "user",
            "cli",
            "mcp",
            "script",
            "remote",
            "app",
            "file"
          ]
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "layout-changed": {
    "additional_properties": false,
    "fields": {
      "active_pane": {
        "capability": "layout-delta-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "layout-changed"
        }
      },
      "layout": {
        "capability": "layout-delta-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "Layout"
        }
      },
      "layout_revision": {
        "capability": "layout-revision-fence-v1",
        "description": "Monotonic layout revision of the screen after this layout change.",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "transaction": {
        "capability": "layout-delta-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "capability": "layout-delta-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "zoomed_pane": {
        "capability": "layout-delta-v1",
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "machine-usage-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "machine-usage-changed"
        }
      },
      "usage": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "MachineUsage"
        }
      }
    },
    "kind": "object"
  },
  "notification": {
    "additional_properties": false,
    "fields": {
      "body": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "desktop": {
        "capability": "notification-desktop-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "notification"
        }
      },
      "level": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "NotificationLevel"
        }
      },
      "notification": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "reply": {
        "capability": "notification-reply-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "source": {
        "capability": "notification-source-v1",
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "NotificationSource"
        }
      },
      "surface": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "output": {
    "additional_properties": false,
    "fields": {
      "colors": {
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "ref",
          "name": "TerminalColors"
        }
      },
      "data": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "output"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "overflow": {
    "additional_properties": false,
    "constraints": [
      "scope and surface are either both present for attach overflow or both absent for subscribe overflow."
    ],
    "fields": {
      "error": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "overflow"
        }
      },
      "scope": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "literal",
          "value": "surface"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "pairing-requested": {
    "additional_properties": false,
    "fields": {
      "code": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "pairing-requested"
        }
      },
      "expires_in": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "peer": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "request": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "pairing-resolved": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "pairing-resolved"
        }
      },
      "request": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "pane-added": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Pane"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "pane-added"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "pane-closed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Pane"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "pane-closed"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "participant-avatar-changed": {
    "additional_properties": false,
    "fields": {
      "avatar": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "participant-avatar-changed"
        }
      },
      "participant": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "personal-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "personal-changed"
        }
      },
      "personal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pins": {
        "capability": "personal-deltas-v1",
        "constraints": [
          "The change set of the list-personal reply's pins since previous_revision, sent with workspaces and only when a pin changed: {removed:[{session_id,workspace_key}], put:[{session_id,workspace_key,profile}], count, digest}. Pins stay in the order of session_id then workspace_key (bytewise). count and digest are the number of pins after the change and a digest of them in order (FNV-1a, 64 bit, over each pin's session_id then a 0x1f byte, workspace_key then a 0x1e byte and profile then a 0x1d byte, as 16 hex digits): a client whose result differs, or that meets a part it does not know, applies nothing of the event and reads list-personal again."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      },
      "previous_revision": {
        "capability": "personal-deltas-v1",
        "constraints": [
          "The personal_revision this subscription was last told (when it started, or by its last personal-changed). Sent only to a subscriber that said personal-deltas-v1 in set-client-info. Apply workspaces only when this is the personal_revision of the list-personal reply you hold; ignore an event whose personal_revision is not above it; read list-personal for any other."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "workspaces": {
        "capability": "personal-deltas-v1",
        "constraints": [
          "The change set of the list-personal reply's workspaces since previous_revision: {removed:[{session_id,workspace_key}], placed:[{after:{session_id,workspace_key}|null,row}], count, order}. Rows are placed in order, each right after the row it names (null: first), without index: number the rows by their place. count and order (FNV-1a 64 of the keys in order) are the result's; read list-personal when yours differ. Absent when the change is not one of the workspace rows' order and the pins (pins) alone."
        ],
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "ref",
          "name": "JsonValue"
        }
      }
    },
    "kind": "object"
  },
  "phone-open-link": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "phone-open-link"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "program-status-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "program-status-changed"
        }
      },
      "program_status": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ShownProgramStatus"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "render-delta": {
    "additional_properties": false,
    "constraints": [
      "size is present if and only if the surface resized; every resize has full:true."
    ],
    "fields": {
      "cursor": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "RenderCursor"
        }
      },
      "default_bg": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "default_fg": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "render-delta"
        }
      },
      "full": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "graphics": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "RenderGraphicsDelta"
        }
      },
      "history_epoch": {
        "nullable": false,
        "presence": "optional",
        "since": 10,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderRow"
          },
          "kind": "array"
        }
      },
      "scrollback_rows": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "size": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Size"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "render-state": {
    "additional_properties": false,
    "fields": {
      "cursor": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "RenderCursor"
        }
      },
      "default_bg": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "default_fg": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "ColorHex"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "render-state"
        }
      },
      "graphics": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "RenderGraphics"
        }
      },
      "history_epoch": {
        "nullable": false,
        "presence": "required",
        "since": 10,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "RenderRow"
          },
          "kind": "array"
        }
      },
      "scrollback_rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint32"
        }
      },
      "size": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Size"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "resized": {
    "additional_properties": false,
    "constraints": [
      "At least one of replay and data is present; replay is canonical from protocol 7."
    ],
    "fields": {
      "colors": {
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "ref",
          "name": "TerminalColors"
        }
      },
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "data": {
        "description": "Protocol 6 compatibility field.",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "resized"
        }
      },
      "history_rows_omitted": {
        "capability": "attach-replay-history-window-v1",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kitty_graphics_state": {
        "nullable": false,
        "presence": "optional",
        "since": 10,
        "type": {
          "kind": "ref",
          "name": "KittyGraphicsState"
        }
      },
      "kitty_image_aliases": {
        "nullable": false,
        "presence": "optional",
        "since": 9,
        "type": {
          "items": {
            "kind": "ref",
            "name": "KittyImageAlias"
          },
          "kind": "array"
        }
      },
      "replay": {
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "screen-added": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Screen"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "screen-added"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "screen-changed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Screen"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "screen-changed"
        }
      },
      "index": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "transaction": {
        "default": null,
        "description": "The numeric transaction of the request that changed the screen (set-column-dock, set-row-heights, float-pane), as a decimal string, when it sent one.",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "screen-closed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Screen"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "screen-closed"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "screen-device-changed": {
    "additional_properties": false,
    "constraints": [
      "Delivered only to authenticated owner app subscribers (local Unix or owner WebSocket); page relays, paired clients, and other remote clients do not receive it.",
      "The subscription sends one current-value replay before live events. A null replay or event means the worker has no available screen identity."
    ],
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "screen-device-changed"
        }
      },
      "screen_device_id": {
        "description": "The authenticated worker screen UUID, or null when the worker is unavailable.",
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "screen-renamed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Screen"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "screen-renamed"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "scroll-changed": {
    "additional_properties": false,
    "fields": {
      "at_bottom": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "scroll-changed"
        }
      },
      "offset": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "selection-changed": {
    "additional_properties": false,
    "fields": {
      "active": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "boolean"
        }
      },
      "active_workspace": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "selection-changed"
        }
      },
      "screens": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "SelectionScreen"
          },
          "kind": "array"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "settings-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "settings-changed"
        }
      },
      "keys": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "scalar",
            "name": "string"
          },
          "kind": "array"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "enum",
          "values": [
            "user",
            "cli",
            "mcp",
            "script",
            "remote",
            "app",
            "file"
          ]
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "sidebar-doc-changed": {
    "additional_properties": false,
    "fields": {
      "changes": {
        "nullable": false,
        "presence": "required",
        "type": {
          "items": {
            "kind": "ref",
            "name": "JsonValue"
          },
          "kind": "array"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "sidebar-doc-changed"
        }
      },
      "previous_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "size-state": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "size-state"
        }
      },
      "self_participant": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "state": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "SizeState"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "stash-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "stash-changed"
        }
      },
      "revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "status": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "status"
        }
      },
      "message": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "surface-exited": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "surface-exited"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "surface-output": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "surface-output"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "surface-resize-failed": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "error": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "surface-resize-failed"
        }
      },
      "reservation_id": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "retry_after_ms": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "surface-resized": {
    "additional_properties": false,
    "fields": {
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "surface-resized"
        }
      },
      "reservation_id": {
        "nullable": true,
        "presence": "required",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "tab-added": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Tab"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "tab-added"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "transaction": {
        "default": null,
        "description": "The transaction of the create request that made the tab, when it sent one (conversation-tab-transaction-v1, tab-create-place-v1).",
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "tab-changed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Tab"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "tab-changed"
        }
      },
      "index": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "transaction": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "tab-closed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Tab"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "tab-closed"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "tab-renamed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Tab"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "tab-renamed"
        }
      },
      "pane": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "screen": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "terminal-clipboard-read": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "terminal-clipboard-read"
        }
      },
      "host": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalClipboardHost"
        }
      },
      "location": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "TerminalClipboardLocation"
        }
      },
      "request_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "terminal-clipboard-read-cancelled": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "terminal-clipboard-read-cancelled"
        }
      },
      "request_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "terminal-input-unclaimed": {
    "additional_properties": false,
    "fields": {
      "bytes_base64": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "terminal-input-unclaimed"
        }
      },
      "reason": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "terminal-reaped": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "terminal-reaped"
        }
      },
      "grace_ms": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "terminal": {
        "nullable": true,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "terminal-registry-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "terminal-registry-changed"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "refetch": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "terminal-events-or-list-terminals"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "title-changed": {
    "additional_properties": false,
    "fields": {
      "activity": {
        "nullable": true,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "title-changed"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "text": {
        "nullable": false,
        "presence": "optional",
        "since": 12,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "title": {
        "nullable": false,
        "presence": "optional",
        "since": 7,
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "tree-changed": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "tree-changed"
        }
      }
    },
    "kind": "object"
  },
  "url-open": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "url-open"
        }
      },
      "request_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "terminal_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "url": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "vt-state": {
    "additional_properties": false,
    "fields": {
      "colors": {
        "nullable": false,
        "presence": "optional",
        "since": 6,
        "type": {
          "kind": "ref",
          "name": "TerminalColors"
        }
      },
      "cols": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "data": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Base64"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "vt-state"
        }
      },
      "history_rows_omitted": {
        "capability": "attach-replay-history-rows-v1",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "history_rows_skipped": {
        "capability": "attach-replay-history-window-v1",
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "kitty_graphics_state": {
        "nullable": false,
        "presence": "optional",
        "since": 10,
        "type": {
          "kind": "ref",
          "name": "KittyGraphicsState"
        }
      },
      "kitty_image_aliases": {
        "nullable": false,
        "presence": "optional",
        "since": 9,
        "type": {
          "items": {
            "kind": "ref",
            "name": "KittyImageAlias"
          },
          "kind": "array"
        }
      },
      "rows": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint16"
        }
      },
      "surface": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "window-title-requested": {
    "additional_properties": false,
    "fields": {
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "window-title-requested"
        }
      },
      "title": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      }
    },
    "kind": "object"
  },
  "workspace-added": {
    "additional_properties": false,
    "constraints": [
      "origin and mutation_id are either both present or both absent."
    ],
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Workspace"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "workspace-added"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "mutation_id": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "workspace-changed": {
    "additional_properties": false,
    "constraints": [
      "origin and mutation_id are either both present or both absent."
    ],
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Workspace"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "workspace-changed"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "default": null,
        "nullable": true,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "mutation_id": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "workspace-closed": {
    "additional_properties": false,
    "constraints": [
      "origin and mutation_id are either both present or both absent."
    ],
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Workspace"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "workspace-closed"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "mutation_id": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "workspace-moved": {
    "additional_properties": false,
    "constraints": [
      "origin and mutation_id are either both present or both absent."
    ],
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Workspace"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "workspace-moved"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "index": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      },
      "mutation_id": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  },
  "workspace-presentation-changed": {
    "additional_properties": false,
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Workspace"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "workspace-presentation-changed"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      }
    },
    "kind": "object"
  },
  "workspace-renamed": {
    "additional_properties": false,
    "constraints": [
      "origin and mutation_id are either both present or both absent."
    ],
    "fields": {
      "entity": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Workspace"
        }
      },
      "event": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "literal",
          "value": "workspace-renamed"
        }
      },
      "generation": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "mutation_id": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "origin": {
        "nullable": false,
        "presence": "optional",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "registry_id": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "string"
        }
      },
      "workspace": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "ref",
          "name": "Id"
        }
      },
      "workspace_revision": {
        "nullable": false,
        "presence": "required",
        "type": {
          "kind": "scalar",
          "name": "uint64"
        }
      }
    },
    "kind": "object"
  }
};

export type CmuxAuthority = typeof COMMAND_METADATA[keyof typeof COMMAND_METADATA]["authority"];
export type CmuxProfile = keyof typeof PROFILES;
export type EmittedEventName = {
  [E in keyof typeof EVENT_METADATA]:
    typeof EVENT_METADATA[E]["emission"] extends "emitted" ? E : never;
}[keyof typeof EVENT_METADATA];
