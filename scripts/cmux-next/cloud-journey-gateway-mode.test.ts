import { describe, expect, test } from "bun:test";
import { gatewayModeAction, gatewayModeRestore, strandedGatewayMode, stubGatewayRecheck } from "./cloud-journey";

describe("strandedGatewayMode", () => {
  test("gateway mode with no gateway online is stranded", () => {
    expect(strandedGatewayMode({ gateway: { mode: "gateway", online: false } })).toBe(true);
    expect(strandedGatewayMode({ gateway: { mode: "gateway" } })).toBe(true);
  });
  test("an online gateway, off, joined or an unreadable answer is left alone", () => {
    expect(strandedGatewayMode({ gateway: { mode: "gateway", online: true } })).toBe(false);
    expect(strandedGatewayMode({ gateway: { mode: "off", online: false } })).toBe(false);
    expect(strandedGatewayMode({ gateway: { mode: "joined", online: false } })).toBe(false);
    expect(strandedGatewayMode(null)).toBe(false);
    expect(strandedGatewayMode({})).toBe(false);
  });
});

describe("gatewayModeAction", () => {
  test("a model stub run sets gateway mode off, online or not (runs 46144617765, 46134801449)", () => {
    expect(gatewayModeAction({ gateway: { mode: "gateway", online: true } }, false, true)).toBe("off");
    expect(gatewayModeAction({ gateway: { mode: "gateway", online: false } }, false, true)).toBe("off");
    expect(gatewayModeAction({ gateway: { mode: "off", online: true } }, false, true)).toBe("keep");
    expect(gatewayModeAction({ gateway: { mode: "joined", online: true } }, false, true)).toBe("keep");
    expect(gatewayModeAction(null, false, true)).toBe("keep");
  });
  test("a run with a login sets only a stranded team back to off", () => {
    expect(gatewayModeAction({ gateway: { mode: "gateway", online: false } }, false)).toBe("off");
    expect(gatewayModeAction({ gateway: { mode: "gateway", online: true } }, false)).toBe("keep");
    expect(gatewayModeAction({ gateway: { mode: "off", online: false } }, false)).toBe("keep");
  });
  test("a run whose only model route is the gateway never sets the team off (run 46059370159)", () => {
    expect(gatewayModeAction({ gateway: { mode: "off", online: false } }, true)).toBe("gateway");
    expect(gatewayModeAction({ gateway: { mode: "off", online: true } }, true)).toBe("gateway");
    expect(gatewayModeAction({ gateway: { mode: "gateway", online: true } }, true)).toBe("keep");
    expect(gatewayModeAction({ gateway: { mode: "gateway", online: false } }, true)).toBe("offline");
    expect(gatewayModeAction(null, true)).toBe("keep");
  });
});

describe("gatewayModeRestore", () => {
  test("a run that set gateway mode itself puts back what it found, so the team rests off", () => {
    expect(gatewayModeRestore({ gateway: { mode: "off", online: true } }, "gateway")).toBe("off");
    expect(gatewayModeRestore({ gateway: { mode: "joined", online: true } }, "gateway")).toBe("joined");
    expect(gatewayModeRestore(null, "gateway")).toBe("off");
  });
  test("a stub run that set a leftover gateway mode off leaves it off (runs 46444054979..46484461974: no spare claimed)", () => {
    expect(gatewayModeRestore({ gateway: { mode: "gateway", online: false } }, "off", true)).toBeNull();
    expect(gatewayModeRestore({ gateway: { mode: "gateway" } }, "off", true)).toBeNull();
  });
  test("a stub run never puts gateway back, gateway online or not (run 46526655218: an overlapping leg's restore sent the next leg's Claude to a real model upstream)", () => {
    expect(gatewayModeRestore({ gateway: { mode: "gateway", online: true } }, "off", true)).toBeNull();
  });
  test("keep, offline and a login run's stranded heal restore nothing", () => {
    expect(gatewayModeRestore({ gateway: { mode: "off" } }, "keep", true)).toBeNull();
    expect(gatewayModeRestore({ gateway: { mode: "gateway", online: false } }, "offline")).toBeNull();
    expect(gatewayModeRestore({ gateway: { mode: "gateway", online: false } }, "off")).toBeNull();
  });
});

describe("stubGatewayRecheck", () => {
  test("a stub leg sets the team off again when it went back to gateway mode before its create", () => {
    expect(stubGatewayRecheck({ gateway: { mode: "gateway", online: true } })).toBe("off");
    expect(stubGatewayRecheck({ gateway: { mode: "gateway", online: false } })).toBe("off");
    expect(stubGatewayRecheck({ gateway: { mode: "off" } })).toBe("keep");
    expect(stubGatewayRecheck({ gateway: { mode: "joined" } })).toBe("keep");
    expect(stubGatewayRecheck(null)).toBe("keep");
  });
});
