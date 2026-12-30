// l10n-allow-file: test fixtures.
import { QueryClientProvider } from "@tanstack/react-query";
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { installDom } from "../src/pages/settings/testDom";
import { installVirtualSizes } from "./support/virtualSizes";
import { installCardRects, settingsCardSizes } from "./support/settingsCardSizes";

const restore = installDom();
afterAll(() => restore());
installVirtualSizes({ HTMLElement: globalThis.window.HTMLElement }, settingsCardSizes);
installCardRects({ HTMLElement: globalThis.window.HTMLElement });

const { renderCard, settle } = await import("../src/pages/settings/testing");
const { useStore } = await import("../src/pages/settings/context");
const { ArchivedWorkspacesCard } = await import("../src/pages/settings/components/ArchivedWorkspacesCard");
const { HelperAppsCard } = await import("../src/pages/settings/components/HelperAppsCard");
const { MachinesSection } = await import("../src/pages/settings/components/HostSections");
const { KeysCard } = await import("../src/pages/settings/components/KeysCard");
const { SharedLinksCard } = await import("../src/pages/settings/components/SharedLinksCard");

function WithQuery({ children }: { children: ReactNode }) {
  const store = useStore();
  return (
    <QueryClientProvider client={store.queryClient}>
      <main className="content">{children}</main>
    </QueryClientProvider>
  );
}

function setHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
}

function dispatchVisibility(doc: Document, hidden: boolean) {
  setHidden(doc, hidden);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

const originalScroll = window.HTMLElement.prototype.scrollIntoView;
let activePage: Awaited<ReturnType<typeof renderCard>> | null = null;

afterEach(() => {
  setHidden(document, false);
  activePage?.unmount();
  activePage = null;
  window.HTMLElement.prototype.scrollIntoView = originalScroll;
});

describe("Wave 76 hidden-tab deferred settings card reveals", () => {
  const cases: Array<{ name: string; cardAttr: string; element: ReactNode }> = [
    {
      name: "ArchivedWorkspacesCard",
      cardAttr: "archivedWorkspaces",
      element: (
        <WithQuery>
          <ArchivedWorkspacesCard reveal />
        </WithQuery>
      ),
    },
    {
      name: "HelperAppsCard",
      cardAttr: "helperApps",
      element: (
        <WithQuery>
          <HelperAppsCard reveal />
        </WithQuery>
      ),
    },
    {
      name: "HostSections MachinesSection",
      cardAttr: "machines",
      element: (
        <WithQuery>
          <MachinesSection title="Machines" reveal />
        </WithQuery>
      ),
    },
    {
      name: "KeysCard",
      cardAttr: "keyRequests",
      element: (
        <WithQuery>
          <KeysCard reveal />
        </WithQuery>
      ),
    },
    {
      name: "SharedLinksCard",
      cardAttr: "sharedLinks",
      element: (
        <WithQuery>
          <SharedLinksCard reveal />
        </WithQuery>
      ),
    },
  ];

  for (const item of cases) {
    test(`${item.name} defers scrollIntoView while hidden, replays once on visible return, and cleans up on unmount`, async () => {
      const scrolled: string[] = [];
      window.HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
        scrolled.push(this.dataset.card ?? "");
      };

      setHidden(document, true);
      activePage = await renderCard(item.element);
      await settle();
      expect(scrolled).toEqual([]);

      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolled).toEqual([item.cardAttr]);

      // Repeated visibility cycles do not scroll again.
      await act(async () => {
        dispatchVisibility(document, true);
        dispatchVisibility(document, false);
      });
      expect(scrolled).toEqual([item.cardAttr]);

      activePage.unmount();
      activePage = null;

      // Unmounting while hidden cleans up the deferred listener cleanly.
      setHidden(document, true);
      activePage = await renderCard(item.element);
      await settle();
      activePage.unmount();
      activePage = null;
      await act(async () => {
        dispatchVisibility(document, false);
      });
      expect(scrolled).toEqual([item.cardAttr]);
    });
  }
});
