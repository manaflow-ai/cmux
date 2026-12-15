// Separate module from PrivacySectionCard.tsx so Fast Refresh keeps component-only exports
// (scripts/check-refresh-exports.mjs).

export type PrivacyItemSpec = {
  readonly key: string;
  readonly shortLabel: string;
  readonly icon: string;
};

export type PrivacyGroupSpec = {
  readonly id: string;
  readonly title: string;
  readonly items: readonly PrivacyItemSpec[];
};

export const PRIVACY_GROUPS: readonly PrivacyGroupSpec[] = [
  {
    id: "privacy.local-data",
    title: "Data on This Mac",
    items: [
      { key: "history.terminalCommands", shortLabel: "Record terminal commands", icon: "terminal" },
      { key: "home.attachments.keepLocation", shortLabel: "Keep photo & video location", icon: "photo" },
      { key: "home.clipboardHistory", shortLabel: "Clipboard history in + menu", icon: "square.stack" },
    ],
  },
  {
    id: "privacy.network-diagnostics",
    title: "Network and Diagnostics",
    items: [
      { key: "browser.omnibar.remoteSuggestions", shortLabel: "Search suggestions", icon: "search" },
      { key: "announcements.fetch", shortLabel: "Check for announcements", icon: "bell" },
      { key: "app.sendAnonymousTelemetry", shortLabel: "Crash reports and analytics", icon: "warning" },
      { key: "diagnostics.hangReports", shortLabel: "Send hang reports", icon: "laptopcomputer" },
    ],
  },
];

export const PRIVACY_ROW_KEYS: ReadonlySet<string> = new Set(
  PRIVACY_GROUPS.flatMap((group) => group.items.map((item) => item.key)),
);
