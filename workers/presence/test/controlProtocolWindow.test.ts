// RFD 0246 rule 2: the control envelope's `v` is read by a window, not an
// equality; rule 7: a `v` outside it gets a typed `version.incompatible` error
// frame naming who updates, never a silent drop.

import { describe, expect, it } from "bun:test";
import {
  CONTROL_PROTOCOL_MIN,
  CONTROL_PROTOCOL_VERSION,
  controlProtocolIncompatible,
  decodeControlFrame,
  speaksControlProtocol,
} from "../src/controlPlane";

const hello = (v: unknown) => ({
  v,
  type: "hello",
  payload: { endpointId: "a".repeat(64), wantPasses: false },
});

describe("control protocol window", () => {
  it("reads every version from the oldest supported to the current one", () => {
    for (let v = CONTROL_PROTOCOL_MIN; v <= CONTROL_PROTOCOL_VERSION; v += 1) {
      expect(speaksControlProtocol(v)).toBe(true);
      expect(controlProtocolIncompatible(v)).toBeNull();
    }
  });

  it("an envelope inside the window decodes as before", () => {
    const decoded = decodeControlFrame(hello(CONTROL_PROTOCOL_VERSION));
    expect(decoded?.kind).toBe("hello");
  });

  it("an older client below the window gets a typed error naming the client", () => {
    const frame = controlProtocolIncompatible(CONTROL_PROTOCOL_MIN - 1);
    expect(frame?.type).toBe("error");
    expect(frame?.payload.code).toBe("version.incompatible");
    expect(frame?.payload.message).toContain("update the client");
    expect(frame?.payload.retryable).toBe(false);
    expect(decodeControlFrame(hello(CONTROL_PROTOCOL_MIN - 1))).toBeNull();
  });

  it("a newer client past the window gets a typed error naming the server", () => {
    const frame = controlProtocolIncompatible(CONTROL_PROTOCOL_VERSION + 1);
    expect(frame?.payload.code).toBe("version.incompatible");
    expect(frame?.payload.message).toContain("update the server");
  });

  it("a `v` that is not an integer is not a version verdict", () => {
    expect(controlProtocolIncompatible("1")).toBeNull();
    expect(controlProtocolIncompatible(undefined)).toBeNull();
  });
});
