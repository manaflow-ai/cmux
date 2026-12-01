import { IrohInvalidInputError } from "../iroh/errors";
import {
  parseIrohDiscoveryScope,
  type IrohDiscoveryScope,
} from "../iroh/discoveryScope";

export const CONNECTIVITY_PROTOCOL_VERSION = 2;
export const SCOPED_CONNECTIVITY_PROTOCOL_VERSION = 3;

/** The request versions each sync endpoint reads (RFD 0246 rule 2: a window, not an
 *  equality). Raising a `min` is its own PR, quoting the inventory. */
export const CONNECTIVITY_PROTOCOL_WINDOW = { min: 2, max: CONNECTIVITY_PROTOCOL_VERSION } as const;
export const SCOPED_CONNECTIVITY_PROTOCOL_WINDOW = {
  min: 3,
  max: SCOPED_CONNECTIVITY_PROTOCOL_VERSION,
} as const;

/** A request version outside the endpoint's window: a typed code naming who updates
 *  (RFD 0246 rule 7), not the shape error. */
export const CONNECTIVITY_VERSION_INCOMPATIBLE = "version.incompatible";

function requireProtocolInWindow(
  version: unknown,
  window: { readonly min: number; readonly max: number },
): void {
  if (!Number.isSafeInteger(version)) {
    throw new IrohInvalidInputError({ code: "invalid_connectivity_sync" });
  }
  if ((version as number) < window.min || (version as number) > window.max) {
    throw new IrohInvalidInputError({ code: CONNECTIVITY_VERSION_INCOMPATIBLE });
  }
}

export type ConnectivitySyncRequest = {
  readonly protocol_version: typeof CONNECTIVITY_PROTOCOL_VERSION;
  readonly known_revision: number | null;
};

export type ScopedConnectivitySyncRequest = {
  readonly protocol_version: typeof SCOPED_CONNECTIVITY_PROTOCOL_VERSION;
  readonly known_revision: number | null;
  readonly discovery_scope: IrohDiscoveryScope;
};

export function parseConnectivitySyncRequest(value: unknown): ConnectivitySyncRequest {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new IrohInvalidInputError({ code: "invalid_connectivity_sync" });
  }
  const record = value as Record<string, unknown>;
  const keys = Object.keys(record);
  if (
    keys.some((key) => key !== "protocol_version" && key !== "known_revision")
  ) {
    throw new IrohInvalidInputError({ code: "invalid_connectivity_sync" });
  }
  requireProtocolInWindow(record.protocol_version, CONNECTIVITY_PROTOCOL_WINDOW);
  const knownRevision = record.known_revision;
  if (
    knownRevision !== null
    && (
      !Number.isSafeInteger(knownRevision)
      || (knownRevision as number) < 0
    )
  ) {
    throw new IrohInvalidInputError({ code: "invalid_connectivity_sync" });
  }
  return {
    protocol_version: CONNECTIVITY_PROTOCOL_VERSION,
    known_revision: knownRevision as number | null,
  };
}

export function parseScopedConnectivitySyncRequest(
  value: unknown,
): ScopedConnectivitySyncRequest {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new IrohInvalidInputError({ code: "invalid_connectivity_sync" });
  }
  const record = value as Record<string, unknown>;
  const keys = Object.keys(record);
  if (
    keys.length !== 3
    || keys.some((key) =>
      key !== "protocol_version"
      && key !== "known_revision"
      && key !== "discovery_scope")
  ) {
    throw new IrohInvalidInputError({ code: "invalid_connectivity_sync" });
  }
  requireProtocolInWindow(record.protocol_version, SCOPED_CONNECTIVITY_PROTOCOL_WINDOW);
  const knownRevision = record.known_revision;
  if (
    knownRevision !== null
    && (
      !Number.isSafeInteger(knownRevision)
      || (knownRevision as number) < 0
    )
  ) {
    throw new IrohInvalidInputError({ code: "invalid_connectivity_sync" });
  }
  return {
    protocol_version: SCOPED_CONNECTIVITY_PROTOCOL_VERSION,
    known_revision: knownRevision as number | null,
    discovery_scope: parseIrohDiscoveryScope(record.discovery_scope),
  };
}
