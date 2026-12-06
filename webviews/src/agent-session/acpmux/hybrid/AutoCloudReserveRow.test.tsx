// Session Info's AutoCloud row in Remote Control's old slot. Leo, 2026-12-01: "the remote control row i was thinking
// about it being the autocloud slider for how many resources it'd be until auto moving to cloud and back and
// whatnot".
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { setChatDisplay } from "../chatDisplay";
import { translate } from "../i18n";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { placeOf, reserveOf, type PlaceReserve } from "../place/placeModel";
import type { HybridPin } from "./hybridModel";

// AutoCloud is behind its feature flag (`labs.autoCloud`, default off); these tests draw it on.
setChatDisplay({ "labs.autoCloud": true });

const OVER: PlaceReserve = { keep: 75, stops: [0, 25, 50, 75], index: 3, limit: 25, used: 38, over: true };

function environment(pin: HybridPin, reserve: PlaceReserve | undefined, modes = ["local", "cloud", "auto"] as const) {
  const html = renderToStaticMarkup(
    <EnvironmentSection
      summary={{ sessionId: "s", hostKind: "local", cwd: "/Users/demo/Projects/atlas" }}
      machineName="Studio Mac"
      cloud={{
        view: { lit: false, pin, at: "local", used: 0, total: 0 },
        setPin: () => undefined,
        modes,
        ...(reserve ? { reserve, setReserve: () => undefined } : {}),
      }}
      remoteControl={{ on: false, set: () => undefined }}
    />,
  );
  return new JSDOM(html).window.document;
}

test("on AutoCloud: the slider at the kept stop, the agents' use against the limit, over in warning, Remote Control under it", () => {
  const doc = environment("auto", OVER);
  const row = doc.querySelector<HTMLElement>('[data-testid="session-info-autocloud"]');
  const slider = doc.querySelector<HTMLInputElement>('[data-testid="session-info-autocloud-slider"]');
  expect(row?.dataset.over).toBe("true");
  expect(slider?.disabled).toBe(false);
  expect(slider?.getAttribute("value")).toBe("3");
  expect(slider?.getAttribute("max")).toBe("3");
  const line = doc.querySelector('[data-testid="session-info-autocloud-line"]')?.textContent ?? "";
  expect(line).toContain(translate("sessionInfo.autoCloud.over"));
  const html = doc.body.innerHTML;
  expect(html.indexOf("session-info-autocloud")).toBeLessThan(
    html.indexOf(translate("sessionInfo.environment.remoteControl")),
  );
});

test("off AutoCloud the slider is set aside with the one line that turns it on; no reading or no AutoCloud, no row", () => {
  const off = environment("local", OVER);
  expect(off.querySelector<HTMLInputElement>('[data-testid="session-info-autocloud-slider"]')?.disabled).toBe(true);
  expect(off.querySelector('[data-testid="session-info-autocloud-line"]')?.textContent).toBe(
    translate("sessionInfo.autoCloud.off"),
  );
  expect(environment("auto", undefined).querySelector('[data-testid="session-info-autocloud"]')).toBeNull();
  expect(
    environment("local", OVER, ["local", "cloud"] as never).querySelector('[data-testid="session-info-autocloud"]'),
  ).toBeNull();
});

test("the app's place.reserve parses as Rust wrote it, and a malformed one is dropped", () => {
  expect(reserveOf({ ...OVER, out: "cpu" })).toEqual({ ...OVER, out: "cpu" });
  expect(reserveOf({ keep: 50, stops: [0, 25, 50, 75], index: 2, limit: 50, over: false })?.used).toBeUndefined();
  expect(reserveOf({ keep: "50" })).toBeUndefined();
  expect(reserveOf(undefined)).toBeUndefined();
  expect(placeOf({ mode: "auto", reserve: OVER })?.reserve).toEqual(OVER);
});

test("labs.autoCloud off: no AutoCloud row, Remote Control stands as on base; on: AutoCloud shows and Remote Control stays", () => {
  setChatDisplay({ "labs.autoCloud": false });
  try {
    const off = environment("auto", OVER).body.textContent ?? "";
    expect(off).not.toContain(translate("sessionInfo.autoCloud.name"));
    expect(off).toContain(translate("sessionInfo.environment.remoteControl"));
  } finally {
    setChatDisplay({ "labs.autoCloud": true });
  }
  const on = environment("auto", OVER).body.textContent ?? "";
  expect(on).toContain(translate("sessionInfo.autoCloud.name"));
  expect(on).toContain(translate("sessionInfo.environment.remoteControl"));
});
