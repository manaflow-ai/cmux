import { afterEach, describe, expect, test } from "bun:test";
import {
  cloudDefaultSizeFromReply,
  defaultCloudSize,
  publishHostDefaultSize,
  resetCloudDefaultSizeForTest,
} from "../src/agent-session/acpmux/cloudOptions/defaultSize";
import {
  configureInboxNoticeLook,
  foldsThreads,
  inboxNoticeLook,
} from "../src/agent-session/acpmux/conversation/inboxNoticeLook";
import { configureInboxThreadLook, inboxThreadLook } from "../src/agent-session/acpmux/conversation/inboxThreadLook";
import { configureMessageLineLook, messageLineLook } from "../src/agent-session/acpmux/conversation/messageLineLook";
import { configureNoticeRowLook, noticeRowLook } from "../src/agent-session/acpmux/conversation/noticeRowLook";
import { configureReceivedLook, receivedLook } from "../src/agent-session/acpmux/conversation/receivedLook";
import { openHarnessesPage, registerHarnessesPage } from "../src/agent-session/acpmux/harnesses/harnessesPage";
import { setStartRecoveryPreview } from "../src/agent-session/acpmux/startRecoveryPreview";
import { configureToolRunLook } from "../src/agent-session/acpmux/toolRunLook";
import { DiagramLightboxStore } from "../src/pages/markdown/diagramLightboxStore";

afterEach(() => {
  resetCloudDefaultSizeForTest();
  configureMessageLineLook("single");
  configureInboxNoticeLook("group");
  configureInboxThreadLook("inline");
  configureNoticeRowLook("dot");
  configureReceivedLook("line");
  configureToolRunLook("kind");
  setStartRecoveryPreview(false);
});

describe("Wave 125 120Hz perf regressions", () => {
  test("defaultSize maps auto and valid sizes and resets cleanly", () => {
    expect(cloudDefaultSizeFromReply({ defaultSize: "auto" })).toBe("sm");
    expect(cloudDefaultSizeFromReply({ defaultSize: "lg" })).toBe("lg");
    expect(cloudDefaultSizeFromReply({ defaultSize: "unknown" })).toBeUndefined();
    publishHostDefaultSize("lg");
    expect(defaultCloudSize()).toBe("lg");
    resetCloudDefaultSizeForTest();
    expect(defaultCloudSize()).toBe("sm");
  });

  test("conversation look stores validate via direct equality without .find closures", () => {
    configureMessageLineLook("stacked");
    expect(messageLineLook()).toBe("stacked");
    configureMessageLineLook("invalid");
    expect(messageLineLook()).toBe("single");

    expect(foldsThreads("group")).toBe(true);
    expect(foldsThreads("group-chevron")).toBe(true);
    expect(foldsThreads("group-count")).toBe(true);
    expect(foldsThreads("lines")).toBe(false);
    expect(foldsThreads("card")).toBe(false);
    configureInboxNoticeLook("card");
    expect(inboxNoticeLook()).toBe("card");
    configureInboxNoticeLook("bogus");
    expect(inboxNoticeLook()).toBe("group");

    configureInboxThreadLook("drill");
    expect(inboxThreadLook()).toBe("drill");
    configureInboxThreadLook("bogus");
    expect(inboxThreadLook()).toBe("inline");

    configureNoticeRowLook("trailing");
    expect(noticeRowLook()).toBe("trailing");
    configureNoticeRowLook("bogus");
    expect(noticeRowLook()).toBe("dot");

    configureReceivedLook("card");
    expect(receivedLook()).toBe("card");
    configureReceivedLook("bogus");
    expect(receivedLook()).toBe("line");
  });

  test("harnessesPage registers, opens, and unregisters cleanly", () => {
    expect(openHarnessesPage()).toBe(false);
    let opened = 0;
    const fn = () => {
      opened += 1;
    };
    const unregister = registerHarnessesPage(fn);
    expect(openHarnessesPage()).toBe(true);
    expect(opened).toBe(1);
    unregister();
    expect(openHarnessesPage()).toBe(false);
  });

  test("DiagramLightboxStore skips redundant emits and delivers COW snapshots", () => {
    const store = new DiagramLightboxStore();
    const fakeSvg = {} as SVGSVGElement;
    let calls = 0;
    let stop2: (() => void) | undefined;
    const stop1 = store.subscribe(() => {
      calls += 1;
      stop2?.();
    });
    stop2 = store.subscribe(() => {
      calls += 1;
    });
    store.open("Arch", fakeSvg);
    expect(calls).toBe(2);
    expect(store.getSnapshot()).toEqual({ title: "Arch", svg: fakeSvg });
    store.open("Arch", fakeSvg);
    expect(calls).toBe(2);
    store.close();
    expect(calls).toBe(3);
    expect(store.getSnapshot()).toBeNull();
    stop1();
  });
});
