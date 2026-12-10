// l10n-allow-file: gallery fixtures
// Settings > Usage as acpmux's `_acpmux/accounts/usage` answers it (acpmux server/accounts/summary.rs,
// whose tests build the same shapes): the gallery's states and the mock host's default. Times are
// relative to `now` (the gallery clock in the gallery, the real one in tests); every name is a sample.
import type { UsageAccount, UsageSummary, UsageWindow } from "./ops";

export type MockUsageState = "twoAccounts" | "nearLimit" | "claudeNoData" | "skippedKeychain" | "empty" | "unavailable";

const HOUR = 3600;

function win(
  id: string,
  label: string,
  short: string,
  kind: UsageWindow["kind"],
  usedPercent: number,
  resetsAt?: number,
  windowMins?: number,
): UsageWindow {
  return {
    id,
    label,
    short,
    kind,
    usedPercent,
    ...(resetsAt === undefined ? {} : { resetsAt }),
    ...(windowMins === undefined ? {} : { windowMins }),
  };
}

function account(
  fields: Partial<UsageAccount> & Pick<UsageAccount, "id" | "family" | "provider" | "name">,
): UsageAccount {
  const windows = fields.windows ?? [];
  const peak = windows.reduce<UsageWindow | undefined>(
    (best, w) => (best === undefined || w.usedPercent > best.usedPercent ? w : best),
    undefined,
  );
  return {
    email: null,
    plan: null,
    default: false,
    state: windows.length > 0 ? "ok" : "noData",
    ...fields,
    windows,
    ...(peak ? { peak } : {}),
  };
}

/** Every state, its times placed relative to `nowMs`. */
export function mockUsage(nowMs: number = Date.now()): Record<MockUsageState, UsageSummary> {
  const now = Math.floor(nowMs / 1000);
  const checkedAt = now - 60;
  const claude = (windows: UsageWindow[], extra: Partial<UsageAccount> = {}) =>
    account({
      id: "claude-work",
      family: "claude",
      provider: "Claude",
      name: "work",
      email: "sam@example.com",
      plan: "max",
      default: true,
      windows,
      ...extra,
    });
  const codex = (windows: UsageWindow[], extra: Partial<UsageAccount> = {}) =>
    account({
      id: "codex-login",
      family: "codex",
      provider: "Codex",
      name: "personal",
      email: "sam@example.org",
      plan: "pro",
      default: true,
      windows,
      ...extra,
    });
  const claudeOk = [
    win("session", "5-hour", "5h", "session", 42, now + 2 * HOUR + 14 * 60, 300),
    win("weekly", "Weekly", "wk", "weekly", 18, now + 3 * 24 * HOUR + 5 * HOUR, 10080),
    win("weekly_opus", "Weekly · Opus", "opus", "weekly", 7, now + 3 * 24 * HOUR + 5 * HOUR),
  ];
  const codexOk = [
    win("session", "5-hour", "5h", "session", 12, now + 4 * HOUR + 2 * 60, 300),
    win("weekly", "Weekly", "wk", "weekly", 64, now + 5 * 24 * HOUR, 10080),
  ];
  return {
    twoAccounts: { checkedAt, accounts: [claude(claudeOk), codex(codexOk)] },
    nearLimit: {
      checkedAt,
      accounts: [
        claude([
          win("session", "5-hour", "5h", "session", 96, now + 38 * 60, 300),
          win("weekly", "Weekly", "wk", "weekly", 83, now + 2 * 24 * HOUR, 10080),
          win("weekly_opus", "Weekly · Opus", "opus", "weekly", 31, now + 2 * 24 * HOUR),
        ]),
        codex(codexOk),
      ],
    },
    claudeNoData: {
      checkedAt,
      accounts: [
        claude([], {
          state: "noData",
          note: "Claude reports its limits during a chat; run one to see them",
        }),
        account({
          id: "claude-side",
          family: "claude",
          provider: "Claude",
          name: "side",
          email: "sam@example.net",
          plan: "pro",
          windows: [win("session", "5-hour", "5h", "session", 22, now + HOUR + 30 * 60, 300)],
        }),
        codex(codexOk),
      ],
    },
    skippedKeychain: {
      checkedAt,
      accounts: [
        claude(claudeOk),
        codex([], {
          plan: null,
          state: "skipped",
          note: "Codex keeps this login in the keychain; cmux does not read it",
        }),
      ],
    },
    empty: { checkedAt, accounts: [] },
    unavailable: { accounts: [], unavailable: true },
  };
}
