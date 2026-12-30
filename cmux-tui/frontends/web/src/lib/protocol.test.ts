import { describe, expect, it } from "vitest";
import { PROTOCOL_MIN, SUPPORTED_PROTOCOL, protocolVerdict, supportsProtocol } from "./protocol";

describe("protocolVerdict (RFD 0246 rule 2: a window, not an equality)", () => {
  it("accepts the current daemon", () => {
    expect(protocolVerdict(SUPPORTED_PROTOCOL)).toEqual({ kind: "accept" });
  });

  it("accepts a newer daemon that still speaks this page's protocol", () => {
    expect(supportsProtocol(SUPPORTED_PROTOCOL + 1)).toBe(true);
    expect(supportsProtocol(SUPPORTED_PROTOCOL + 1, PROTOCOL_MIN)).toBe(true);
  });

  it("accepts the oldest daemon in the window", () => {
    expect(supportsProtocol(PROTOCOL_MIN)).toBe(true);
  });

  it("names a daemon below the window as a typed verdict, not a throw", () => {
    expect(protocolVerdict(PROTOCOL_MIN - 1)).toEqual({
      kind: "daemon_too_old",
      have: PROTOCOL_MIN - 1,
      need: PROTOCOL_MIN,
    });
  });

  it("names a daemon whose min_protocol is past this page", () => {
    expect(protocolVerdict(SUPPORTED_PROTOCOL + 2, SUPPORTED_PROTOCOL + 1)).toEqual({
      kind: "page_too_old",
      have: SUPPORTED_PROTOCOL,
      need: SUPPORTED_PROTOCOL + 1,
    });
  });
});
