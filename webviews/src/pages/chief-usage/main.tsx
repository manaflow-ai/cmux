// Boots Usage & Billing (`cmux-page://cmux.chief-usage/`): the plan, model usage (the Chief Usage
// ledger inside it) and Cloud. In the app the host installs the `cmuxPage` bridge; in the browser dev
// loop (`/chief-usage/?mock`) the mock provider stands in. It reads once on mount and then only when
// the person changes the window or grouping, presses Refresh or comes back from the browser: no
// polling, no timers.
import "../shared/desktop";
import { createRoot } from "react-dom/client";
import { createPageClient, type PageClient } from "../shared/pageClient";
import { holdFirstPaint } from "../shared/paintGate";
import { renderLocalized } from "../shared/localizedRoot";
import table from "./generated/strings.json";
import { BillingStore } from "./billing";
import { MockUsageBillingProvider } from "./mockProvider";
import { ChiefUsageStore } from "./store";
import { UsageBillingPage } from "./UsageBillingPage";
import "../shared/pageBase.css";
import "../../ui/ui.css";
import "./styles.css";

export function mountChiefUsagePage(
  root: HTMLElement,
  client: PageClient | null = defaultClient(),
  options?: { holdPaint?: boolean },
): ChiefUsageStore {
  const store = new ChiefUsageStore(client);
  const billing = new BillingStore(client);
  renderLocalized(
    createRoot(root),
    table,
    (strings) => <UsageBillingPage billing={billing} chief={store} strings={strings} />,
    (strings) => strings.t("usage.page.title"),
  );
  const started = Promise.all([store.start(), billing.load()]);
  if (options?.holdPaint) void holdFirstPaint(started);
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockUsageBillingProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "chief-usage") {
  mountChiefUsagePage(root, defaultClient(), { holdPaint: true });
}
