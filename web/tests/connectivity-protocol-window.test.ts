import { describe, expect, test } from "bun:test";
import {
  CONNECTIVITY_PROTOCOL_WINDOW,
  SCOPED_CONNECTIVITY_PROTOCOL_WINDOW,
  parseConnectivitySyncRequest,
  parseScopedConnectivitySyncRequest,
} from "../services/connectivity/model";

// RFD 0246 rule 2: each sync endpoint reads a window of request versions, not one
// number; rule 7: a version outside it is a typed `version.incompatible`, and a
// malformed version stays the shape error.

function codeOf(run: () => unknown): string | undefined {
  try {
    run();
    return undefined;
  } catch (error) {
    return (error as { code?: string }).code;
  }
}

describe("connectivity sync request window", () => {
  test("every version in the complete-sync window parses", () => {
    for (let v = CONNECTIVITY_PROTOCOL_WINDOW.min; v <= CONNECTIVITY_PROTOCOL_WINDOW.max; v += 1) {
      expect(parseConnectivitySyncRequest({ protocol_version: v, known_revision: null }).known_revision)
        .toBeNull();
    }
  });

  test("outside the complete-sync window is version.incompatible", () => {
    const below = CONNECTIVITY_PROTOCOL_WINDOW.min - 1;
    const above = CONNECTIVITY_PROTOCOL_WINDOW.max + 1;
    expect(codeOf(() => parseConnectivitySyncRequest({ protocol_version: below, known_revision: 0 })))
      .toBe("version.incompatible");
    expect(codeOf(() => parseConnectivitySyncRequest({ protocol_version: above, known_revision: 0 })))
      .toBe("version.incompatible");
  });

  test("a non-integer version is the shape error", () => {
    expect(codeOf(() => parseConnectivitySyncRequest({ protocol_version: "2", known_revision: 0 })))
      .toBe("invalid_connectivity_sync");
  });

  test("outside the scoped window is version.incompatible", () => {
    const below = SCOPED_CONNECTIVITY_PROTOCOL_WINDOW.min - 1;
    expect(codeOf(() => parseScopedConnectivitySyncRequest({
      protocol_version: below,
      known_revision: 0,
      discovery_scope: {},
    }))).toBe("version.incompatible");
  });
});
