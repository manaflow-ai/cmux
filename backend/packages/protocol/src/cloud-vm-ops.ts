import { Schema } from "effect"
import { CloudMachine, MachineId } from "./cloud-machine-ops.ts"
import { def, mutationErrors } from "./op-def.ts"
import { CloudVmNetworkPolicyView } from "./cloud-vm-network-policy.ts"
import { CloudVmReceiverLifecycle } from "./cloud-vm-receiver-ops.ts"

/**
 * The VM daemon's own-machine ops (VM install at bind; coordinator and a9, 2026-10-05). Only a kind
 * "vm" install whose grant has `vm-self` may call them, and only for its bound machine
 * (params.machine = the install's bound_machine, and the machine still names this install). No
 * idempotency key: a report and an event are fresh facts, never replayed. Off MCP, hidden on the CLI.
 */

const Millis = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))
const Short = (max: number) => Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(max))
const VM_ERRORS = [...mutationErrors.filter((c) => c !== "revision.conflict" && c !== "idempotency.conflict"), "cloud.machine.not_found", "cloud.rate_limited"]
const vmDef = <P extends Schema.Top, R extends Schema.Top>(
  name: string,
  cls: "read" | "mutation",
  params: P,
  result: R,
  docs: string,
  errors: ReadonlyArray<string> = VM_ERRORS,
  appendNoKeyDocs = true
) =>
  def({
    name,
    owner: "cloud:CloudDO",
    class: cls,
    ...(cls === "mutation" ? { idempotency: "none" as const } : {}),
    // The no-key mutations keep the catalog rule for key-less ops (install only, execute, off MCP and CLI).
    risk: cls === "read" ? "read" : "execute",
    target: "team",
    principals: ["install"],
    params,
    result,
    errors,
    docs: docs + (cls === "mutation" && appendNoKeyDocs ? " No idempotency key: a report or event is a fresh fact and nothing replays." : "") + (appendNoKeyDocs ? " VM installs only (kind vm, grant vm-self, its own bound machine)." : ""),
    cli: { path: "", visible: false },
    mcp: { expose: "never", group: "cloud" }
  })

export const CloudVmSelfGet = vmDef("cloud.vm.self.get", "read", Schema.Struct({ machine: MachineId }), Schema.Struct({ machine: CloudMachine }), "The VM's own machine record (the public machine view).")
export const CloudVmNetworkPolicy = vmDef("cloud.vm.network_policy", "read", Schema.Struct({ machine: MachineId }), CloudVmNetworkPolicyView,
  "Read the bound VM's current receiving identities and daemon/SSH permissions, joined to original live install grants, team policy and Native service rules. The lease is at most 120 seconds and never outlives an included grant; admit_until, when present, lets the receiver keep this policy through a failed renewal for at most one hour after checked_at. This hidden VM-only read does not activate a listener or mint a dial credential.")

/** At most one report is applied per 10 s per machine; a newer one in that window replaces the pending one (latest wins). */
export const VM_STATUS_MIN_INTERVAL_MS = 10_000
export const VmActivity = Schema.Struct({
  last_user_input_at: Schema.optionalKey(Millis),
  last_agent_action_at: Schema.optionalKey(Millis),
  active_sessions: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0), Schema.isLessThanOrEqualTo(10_000))
})
export const CloudVmStatusReport = vmDef(
  "cloud.vm.status.report",
  "mutation",
  Schema.Struct({
    machine: MachineId,
    state: Schema.Literals(["running", "degraded", "stopping"]),
    daemon: Schema.Struct({ version: Short(64), capabilities: Schema.Array(Short(64)).check(Schema.isMaxLength(32)) }),
    health: Schema.optionalKey(Schema.Struct({ disk_free_mb: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))), load: Schema.optionalKey(Schema.Number.check(Schema.isGreaterThanOrEqualTo(0))) })),
    /** For CloudDO's idle pause: the VM reports, CloudDO never polls it. */
    activity: VmActivity
  }),
  Schema.Struct({ applied: Schema.Boolean }),
  "Report the VM's state, daemon and activity. Coalesced: at most 1 applied per 10 s per machine (applied: false = held, the latest held report applies when the window ends)."
)

/** v1 event kinds and their data (data JSON at most 4 KB; never secrets or page content). */
const Title = Short(200)
const AgentData = Schema.Struct({ title: Schema.optionalKey(Title), agent: Schema.optionalKey(Short(64)), session: Schema.optionalKey(Short(64)) })
export const VM_EVENT_DATA = {
  "agent.started": AgentData,
  "agent.finished": Schema.Struct({ title: Schema.optionalKey(Title), agent: Schema.optionalKey(Short(64)), session: Schema.optionalKey(Short(64)), outcome: Schema.optionalKey(Schema.Literals(["success", "failure", "cancelled"])) }),
  "agent.needs_input": AgentData,
  notification: Schema.Struct({ title: Title, body: Schema.optionalKey(Short(1000)) }),
  "browser.lease.changed": Schema.Struct({ tab: Short(64), state: Schema.Literals(["acquired", "released"]) }),
  "cua.session.started": Schema.Struct({ session: Short(64) }),
  "cua.session.ended": Schema.Struct({ session: Short(64) }),
  "service.port.opened": Schema.Struct({ port: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 65535 })), proto: Schema.Literals(["tcp", "udp"]), process: Schema.optionalKey(Short(64)) }),
  "service.port.closed": Schema.Struct({ port: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 65535 })) })
} as const
export type VmEventKind = keyof typeof VM_EVENT_DATA
export const VM_EVENT_KINDS = Object.keys(VM_EVENT_DATA) as ReadonlyArray<VmEventKind>
export const VM_EVENT_DATA_MAX_BYTES = 4096
/** Per install: 10 events per second, burst 50; excess answers cloud.rate_limited {retry_after_ms}. */
export const VM_EVENT_RATE = { per_second: 10, burst: 50 } as const

export const CloudVmEventEmit = vmDef(
  "cloud.vm.event.emit",
  "mutation",
  Schema.Struct({ machine: MachineId, kind: Schema.Literals(VM_EVENT_KINDS as unknown as [VmEventKind, ...Array<VmEventKind>]), at: Millis, data: Schema.Unknown }),
  Schema.Struct({ delivered: Schema.Boolean }),
  "Send one event to the team's subscribers as the ephemeral team event cloud.machine.event (never stored). v1 kinds only; data per kind, at most 4 KB, URL query strings and fragments removed; 10/s, burst 50 per install."
)

/**
 * A VM principal's durable attention transition. CloudDO uses the event id as
 * the idempotency key while delivering to the owner's APNs devices. This is
 * intentionally separate from the ephemeral VM event stream: a phone that was
 * offline must still receive question, permission, and done notifications.
 */
export const CloudVmAttentionEmit = vmDef(
  "cloud.vm.attention.emit",
  "mutation",
  Schema.Struct({
    machine: MachineId,
    event_id: Short(128),
    kind: Schema.Literals(["question", "permission", "done"]),
    session: Short(128),
    title: Title,
    body: Schema.optionalKey(Short(1000)),
    occurred_at: Millis
  }),
  Schema.Struct({
    delivered: Schema.Boolean,
    replayed: Schema.Boolean,
    correlation_id: Schema.optionalKey(Short(128))
  }),
  "Send a durable APNs attention notification for a Cloud chat question, permission request, or completed turn. The HTTP request has no idempotency key; event_id is the stable replay key: a duplicate event_id and payload replays the original result, while reusing event_id with a different payload is an idempotency conflict. VM installs only (kind vm, grant vm-self, its own bound machine).",
  [...VM_ERRORS, "idempotency.conflict", "owner.unreachable"],
  false
)

/**
 * `cmux machine request` from the agent on the machine (cmuxterm-hq RFD draft agent-work-placement, 9 and 13; Leo,
 * 2026-11-25: "how can an agent know/ask for more capacity?"). Answers at once (MachineRequest.ts): fits, grow (a live
 * resize within the creator's plan), over_plan, fanout (K machines made now; the answer is their handle) or
 * unavailable, with the words the agent reads back.
 */
export const CloudVmMachineRequest = vmDef(
  "cloud.vm.machine.request",
  "mutation",
  Schema.Struct({
    machine: MachineId,
    vcpu: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 4096 })),
    mem_gib: Schema.optionalKey(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 16384 }))),
    fanout: Schema.optionalKey(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 64 }))),
    kind: Schema.optionalKey(Schema.Literals(["linux", "mac", "gpu"])),
    for: Short(500),
    until: Schema.optionalKey(Short(32))
  }),
  Schema.Struct({
    outcome: Schema.Literals(["fits", "grow", "over_plan", "fanout", "unavailable", "refused"]),
    message: Schema.String,
    machine: Schema.String,
    size: Schema.optionalKey(Schema.Struct({ name: Schema.optionalKey(Schema.String), vcpu: Schema.Number, mem_gib: Schema.Number })),
    code: Schema.optionalKey(Schema.String),
    fanout: Schema.optionalKey(
      Schema.Struct({
        handle: Schema.String,
        width: Schema.Number,
        each: Schema.Struct({ name: Schema.optionalKey(Schema.String), vcpu: Schema.Number, mem_gib: Schema.Number }),
        slots: Schema.Array(
          Schema.Struct({
            index: Schema.Number,
            status: Schema.Literals(["created", "refused", "unconfirmed"]),
            machine: Schema.optionalKey(Schema.String),
            code: Schema.optionalKey(Schema.String),
            message: Schema.optionalKey(Schema.String)
          })
        )
      })
    ),
    upgrade_plan: Schema.optionalKey(Schema.String)
  }),
  "Ask for more capacity for the work this machine runs: grows it live within the creator's plan, or says what it takes (over the plan, a kind not offered); past one machine, makes a fan-out of K machines and answers its handle (each machine's id). Never waits for a machine to be ready."
)

/**
 * `cmux machine replace` from the agent on a wedged Cloud machine (RFD 0214 sections 9 and 13; Leo, 2026-11-29: "it has a
 * few break in case of glass type things if it needs"). The platform makes a fresh VM from this machine's disk (its
 * snapshot), the same size and creator, then stops the old one (kept, not deleted). One `cloud.vm.machine.replace` audit
 * line per call: who, why, size, $/h, outcome.
 */
export const CloudVmMachineReplace = vmDef(
  "cloud.vm.machine.replace",
  "mutation",
  Schema.Struct({
    machine: MachineId,
    for: Short(500)
  }),
  Schema.Struct({
    outcome: Schema.Literals(["replaced", "refused", "unavailable"]),
    message: Schema.String,
    old_machine: Schema.String,
    machine: Schema.optionalKey(Schema.String),
    size: Schema.optionalKey(Schema.Struct({ name: Schema.optionalKey(Schema.String), vcpu: Schema.Number, mem_gib: Schema.Number })),
    usd_per_hour: Schema.optionalKey(Schema.Number),
    code: Schema.optionalKey(Schema.String)
  }),
  "Replace this wedged machine: a fresh VM from its disk (snapshot), the same size and creator; the old one is stopped, not deleted. Answers the new machine's id."
)

export const cloudVmOps = [CloudVmSelfGet, CloudVmNetworkPolicy, CloudVmReceiverLifecycle, CloudVmStatusReport, CloudVmEventEmit, CloudVmAttentionEmit, CloudVmMachineRequest, CloudVmMachineReplace] as const
