/**
 * The authenticated caller of one request. Authentication middleware provides
 * it; nothing else constructs one for a request.
 */
import { Context } from "effect";
import type { ApiKeyId, TenantId, UserId } from "../lib/ids.ts";
import type { AgentBudget } from "./agents.ts";
import type { Scope } from "./scopes.ts";

export type Actor =
  | { readonly kind: "session"; readonly userId: UserId }
  | { readonly kind: "api_key"; readonly keyId: ApiKeyId }
  /** A cmux service key acting for the team its request named (cx-b4h.13). */
  | { readonly kind: "service"; readonly serviceId: string };

export interface Principal {
  readonly tenantId: TenantId;
  readonly actor: Actor;
  readonly scopes: ReadonlySet<Scope>;
  /** When set, the caller may reach only these public resource ids, even within its tenant. */
  readonly resourceAllowlist: ReadonlySet<string> | null;
  /** When the credential stops working: an API key's expiry; null for a session or a key without one. */
  readonly credentialExpiresAt: Date | null;
  /**
   * Set when a device signed this request with its install key (mesh M3/M4):
   * the request runs as `actor` (the device's owner), and the audit log
   * records the device as the actor and `actor` as its owner.
   */
  readonly actingDevice?: string;
  /**
   * Set for a service key (cx-b4h.13): the caller reaches only resources that
   * carry every one of these labels, and every VM it creates must carry them.
   */
  readonly requiredLabels?: Readonly<Record<string, string>>;
  /**
   * Set for an agent key: its live-VM and $/h budget. Its confinement is
   * `requiredLabels` (which always holds cmux.agent=<key id>); the VMs it
   * creates get those labels without asking.
   */
  readonly agent?: AgentBudget;
  /**
   * Set for a CI trust row (src/auth/ci-trust.ts): every VM the caller creates pauses once a run lasts this long and
   * is deleted as soon as it stops, so a job that dies before its cleanup leaves nothing running for long.
   */
  readonly maxRunSeconds?: number;
}

/** Whether `labels` carries every label the principal is limited to. */
export const carriesRequiredLabels = (principal: Principal, labels: Readonly<Record<string, string>>): boolean =>
  principal.requiredLabels === undefined || Object.entries(principal.requiredLabels).every(([key, value]) => labels[key] === value);

/** The label the Cloud service puts on every machine it creates, and the one naming the member it created it for. */
export const CLOUD_ROLE_LABEL = "role";
export const CLOUD_ROLE = "cloud";
export const CLOUD_CREATOR_LABEL = "cmux_next_creator";

let cloudCreatorRule = true;
/** CMUX_VM_CLOUD_CREATOR_RULE=off restores the team-wide rule for Cloud machines; anything else keeps the creator rule. */
export const setCloudCreatorRule = (on: boolean): void => {
  cloudCreatorRule = on;
};

export const isCloudCreatorRuleEnabled = (): boolean => cloudCreatorRule;

/**
 * Whether `actor` (an `actorRef` string) may reach a VM or snapshot with these labels under the Cloud creator rule.
 * A Cloud machine (role=cloud) is its creator's: the service that made it reaches it (and decides who shares it), a
 * member's session reaches one labelled with them as its creator, and any caller reaches what it made itself. Other
 * resources are the team's, as before.
 */
export const actorReachesCloudResource = (
  actor: string,
  row: { readonly labels: Readonly<Record<string, string>>; readonly createdBy: string },
  enforceCloudCreatorRule = cloudCreatorRule,
): boolean => {
  if (!enforceCloudCreatorRule || row.labels[CLOUD_ROLE_LABEL] !== CLOUD_ROLE) return true;
  if (actor.startsWith("service:") || row.createdBy === actor) return true;
  return actor.startsWith("user:") && row.labels[CLOUD_CREATOR_LABEL] === actor.slice("user:".length);
};

export const reachesCloudResource = (principal: Principal, row: { readonly labels: Readonly<Record<string, string>>; readonly createdBy: string }): boolean =>
  actorReachesCloudResource(actorRef(principal.actor), row);

export class CurrentPrincipal extends Context.Tag("cmux-vm/CurrentPrincipal")<CurrentPrincipal, Principal>() {}

/** The audit/ownership `created_by` value for an actor. */
export const actorRef = (actor: Actor): string => {
  switch (actor.kind) {
    case "session":
      return `user:${actor.userId}`;
    case "api_key":
      return `key:${actor.keyId}`;
    case "service":
      return `service:${actor.serviceId}`;
  }
};

/** The audit actor of a request and the owner it acted for: a device-signed request is the device, for its owner. */
export const auditActorOf = (principal: Principal): { readonly actor: string; readonly ownerActor: string | null } =>
  principal.actingDevice === undefined
    ? { actor: actorRef(principal.actor), ownerActor: null }
    : { actor: `device:${principal.actingDevice}`, ownerActor: actorRef(principal.actor) };
