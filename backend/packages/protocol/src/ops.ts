import { Schema } from "effect"
import {
  DeviceId,
  DisplayName,
  Grant,
  Host,
  HostId,
  Install,
  InstallId,
  InstallKind,
  OpClass,
  Platform,
  PublicJwk,
  TeamId,
  TeamMember,
  TeamRole,
  UserProfile
} from "./schemas.ts"
import { automationOps } from "./automation-ops.ts"
import { automationSecretOps } from "./automation-secret-ops.ts"
import { integrationOps } from "./integrations.ts"
import { googleOps } from "./google-ops.ts"
import { feedOps } from "./feed.ts"
import { pushOps } from "./push.ts"
import { userConfirmOps } from "./user-confirm-ops.ts"
import { enrollmentOps } from "./enrollment-ops.ts"
import { ssoOps } from "./sso-ops.ts"
import { policyOps } from "./policy-ops.ts"
import { homeOps } from "./ops-home.ts"
import { appKvOps } from "./ops-appkv.ts"
import { networkOps } from "./network-ops.ts"
import { serverOps } from "./server-ops.ts"
import { hostNetworkOps } from "./host-network-ops.ts"
import { usageOps } from "./usage.ts"
import { teamAiLimitOps } from "./team-ai-limit-ops.ts"
import { teamGroupOps } from "./team-group-ops.ts"
import { teamCloudSessionOps } from "./team-cloud-session-ops.ts"
import { UserTeamsList } from "./team-member-ops.ts"
import { teamVmOps } from "./team-vm-ops.ts"
import { teamMemberOps } from "./team-member-ops.ts"
import { teamSshOps } from "./team-ssh-ops.ts"
import { teamAgentKeyOps } from "./team-agent-key-ops.ts"
import { teamProviderKeyOps } from "./team-provider-key-ops.ts"
import { teamModelsPolicyOps } from "./team-models-policy-ops.ts"
import { cloudMachineOps } from "./cloud-machine-ops.ts"
import { cloudEnvironmentOps } from "./cloud-environment-ops.ts"
import { cloudVmOps } from "./cloud-vm-ops.ts"

export { def, mutationErrors, type CloudOpDef } from "./op-def.ts"
import { def, mutationErrors, type CloudOpDef } from "./op-def.ts"


export const UserEnsure = def({
  name: "user.ensure",
  owner: "cloud:UserDO",
  class: "mutation",
  risk: "mutate-own",
  target: "user",
  principals: ["session"],
  params: Schema.Struct({}),
  result: UserProfile,
  errors: mutationErrors,
  docs: "Create or refresh the caller's user record from the Stack session.",
  cli: { path: "account ensure", visible: false },
  mcp: { expose: "never", group: "account" }
})

export const InstallRegister = def({
  name: "install.register",
  owner: "cloud:UserDO",
  class: "mutation",
  risk: "mutate-own",
  target: "install",
  principals: ["session"],
  params: Schema.Struct({
    public_jwk: PublicJwk,
    kind: InstallKind,
    name: DisplayName,
    device_name: DisplayName,
    platform: Platform,
    device: Schema.optionalKey(DeviceId),
    /** Narrows the install's default grant (never widens it); a paired cmux server registers with read and mutate-own only. */
    op_classes: Schema.optionalKey(Schema.Array(OpClass)),
    /** Lets this team's TeamDO revoke the install (a paired server); only the user can bind it. */
    bound_team: Schema.optionalKey(TeamId)
  }),
  result: Install,
  errors: [...mutationErrors, "install.kind_reserved"],
  docs: "Register an install's public key under the signed-in user; returns the install with its default grant. The server kinds vm and daemon are reserved (install.kind_reserved): the server creates those installs itself (pairing, Cloud bind).",
  cli: { path: "install register", visible: true },
  mcp: { expose: "never", group: "account" }
})

export const InstallRename = def({
  name: "install.rename",
  owner: "cloud:UserDO",
  class: "mutation",
  risk: "mutate-own",
  target: "install",
  principals: ["session", "install"],
  params: Schema.Struct({ install: InstallId, name: DisplayName }),
  result: Install,
  errors: [...mutationErrors, "selector.not_found"],
  docs: "Rename an install. An install may rename only itself; the user's session may rename any of its installs.",
  cli: { path: "install rename", visible: true },
  mcp: { expose: "opt_in", group: "account" }
})

export const InstallSignOut = def({
  name: "install.sign_out",
  owner: "cloud:UserDO",
  class: "mutation",
  risk: "mutate-own",
  target: "install",
  principals: ["install"],
  params: Schema.Struct({}),
  result: Install,
  errors: [...mutationErrors],
  docs: "Sign this install out: revokes the calling install (its token, grant, push targets and presence key) so a signed-out device keeps nothing usable.",
  cli: { path: "install sign-out", visible: true },
  mcp: { expose: "never", group: "account" }
})

export const InstallRevoke = def({
  name: "install.revoke",
  owner: "cloud:UserDO",
  class: "mutation",
  risk: "destructive",
  target: "install",
  principals: ["session"],
  params: Schema.Struct({ install: InstallId }),
  result: Install,
  errors: [...mutationErrors, "selector.not_found"],
  docs: "Revoke an install: its tokens stop working within one token lifetime and new tokens are refused.",
  cli: { path: "install revoke", visible: true },
  mcp: { expose: "never", group: "account" }
})

export const InstallList = def({
  name: "install.list",
  owner: "cloud:UserDO",
  class: "read",
  risk: "read",
  target: "install",
  principals: ["session", "install"],
  params: Schema.Struct({}),
  result: Schema.Struct({ user: Schema.NullOr(UserProfile), installs: Schema.Array(Install), grants: Schema.Array(Grant), revision: Schema.String }),
  errors: ["auth.unauthenticated"],
  docs: "List the caller's installs and grants.",
  cli: { path: "install list", visible: true },
  mcp: { expose: "default", group: "account" }
})

export const TeamDirectory = def({
  name: "team.directory",
  owner: "cloud:TeamDO",
  class: "read",
  risk: "read",
  target: "team",
  principals: ["session", "install"],
  params: Schema.Struct({ team: Schema.optionalKey(TeamId) }),
  result: Schema.Struct({ team: TeamId, members: Schema.Array(TeamMember), hosts: Schema.Array(Host), revision: Schema.String }),
  errors: ["auth.unauthenticated", "auth.forbidden"],
  docs: "Read a team's directory: the first 200 members and hosts (U2). Page larger teams with team.members.list and team.hosts.list.",
  cli: { path: "team directory", visible: true },
  mcp: { expose: "default", group: "team" }
})

const PageParams = {
  cursor: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(128))),
  limit: Schema.optionalKey(Schema.Number.check(Schema.isInt(), Schema.isGreaterThanOrEqualTo(1), Schema.isLessThanOrEqualTo(200)))
}

export const TeamMembersList = def({
  name: "team.members.list",
  owner: "cloud:TeamDO",
  class: "read",
  risk: "read",
  target: "team",
  principals: ["session", "install"],
  params: Schema.Struct({ team: Schema.optionalKey(TeamId), ...PageParams, role: Schema.optionalKey(TeamRole) }),
  /** seat_count: members that use a paid seat (every role but guest, spec H12). no_owner: Stack left the team without an owner; a Stack team admin must promote one. */
  result: Schema.Struct({ team: TeamId, members: Schema.Array(TeamMember), member_count: Schema.Number, seat_count: Schema.optionalKey(Schema.Number), no_owner: Schema.optionalKey(Schema.Boolean), next_cursor: Schema.NullOr(Schema.String), revision: Schema.String }),
  errors: ["auth.unauthenticated", "auth.forbidden"],
  docs: "Page a team's members by user id (keyset: pass next_cursor as cursor), optionally one role.",
  cli: { path: "team members", visible: true },
  mcp: { expose: "default", group: "team" }
})

export const TeamHostsList = def({
  name: "team.hosts.list",
  owner: "cloud:TeamDO",
  class: "read",
  risk: "read",
  target: "team",
  principals: ["session", "install"],
  params: Schema.Struct({ team: Schema.optionalKey(TeamId), ...PageParams }),
  result: Schema.Struct({ team: TeamId, hosts: Schema.Array(Host), host_count: Schema.Number, next_cursor: Schema.NullOr(Schema.String), revision: Schema.String }),
  errors: ["auth.unauthenticated", "auth.forbidden"],
  docs: "Page a team's enrolled hosts by host id (keyset: pass next_cursor as cursor).",
  cli: { path: "team hosts", visible: true },
  mcp: { expose: "default", group: "team" }
})

export const HostEnroll = def({
  name: "host.enroll",
  owner: "cloud:TeamDO",
  class: "mutation",
  risk: "mutate-shared",
  target: "host",
  principals: ["install"],
  params: Schema.Struct({ name: DisplayName, platform: Platform }),
  result: Host,
  errors: mutationErrors,
  docs: "Enroll the calling install's machine as a host in the team directory.",
  cli: { path: "host enroll", visible: true },
  mcp: { expose: "never", group: "team" }
})

export const HostRemove = def({
  name: "host.remove",
  owner: "cloud:TeamDO",
  class: "mutation",
  risk: "destructive",
  target: "host",
  principals: ["session", "install"],
  params: Schema.Struct({ host: HostId }),
  result: Schema.Struct({ host: HostId }),
  errors: [...mutationErrors, "selector.not_found"],
  docs: "Remove a host from the team directory (its owner or a team admin).",
  cli: { path: "host remove", visible: true },
  mcp: { expose: "never", group: "team" }
})

export const HostReplicaPurge = def({
  name: "host.replica.purge",
  owner: "cloud:TeamDO",
  class: "mutation",
  risk: "destructive",
  target: "host",
  principals: ["session", "install"],
  params: Schema.Struct({ host: HostId }),
  result: Schema.Struct({ host: HostId }),
  errors: [...mutationErrors, "selector.not_found"],
  docs: "Delete the cloud copy of a host's read replica (its owner only), also while the host is off. The host stays enrolled; it publishes again only while its own app keeps the replica on.",
  cli: { path: "host replica purge", visible: true },
  mcp: { expose: "never", group: "team" }
})

export const cloudOps = [
  UserEnsure,
  InstallRegister,
  InstallRename,
  InstallRevoke,
  InstallSignOut,
  InstallList,
  UserTeamsList,
  TeamDirectory,
  TeamMembersList,
  TeamHostsList,
  HostEnroll,
  HostRemove,
  HostReplicaPurge,
  ...automationOps,
  ...automationSecretOps,
  ...usageOps,
  ...integrationOps,
  ...googleOps,
  ...feedOps,
  ...pushOps,
  ...userConfirmOps,
  ...policyOps,
  ...networkOps,
  ...enrollmentOps,
  ...ssoOps,
  ...serverOps,
  ...hostNetworkOps,
  ...teamVmOps,
  ...teamMemberOps,
  ...teamAiLimitOps,
  ...teamGroupOps,
  ...teamCloudSessionOps,
  ...teamSshOps,
  ...teamAgentKeyOps,
  ...teamProviderKeyOps,
  ...teamModelsPolicyOps,
  ...cloudMachineOps,
  ...cloudEnvironmentOps,
  ...cloudVmOps,
  ...homeOps,
  ...appKvOps
] as const

export type CloudOpName = (typeof cloudOps)[number]["name"]

export const cloudOpByName: ReadonlyMap<string, CloudOpDef> = new Map(cloudOps.map((o) => [o.name, o as CloudOpDef]))
