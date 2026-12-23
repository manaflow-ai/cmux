// l10n-allow-file: stack labels and method captions align with the Models collapsible-stacks UI.
import { dedupeAccountsByEmail } from "../../shared/dedupeAccountsByEmail";
import type { AcpmuxUsageLimits } from "../../../agent-session/acpmux/model";
import type { ModelConnection, ModelDeviceProvider, ProviderAccount } from "../ops";
import { ENDPOINT_MARK, endpointPresetId, providerById, providerName, type CatalogProvider } from "../providerCatalog";
import { markOf } from "./modelConnections";

export type StackLoginMethodId = "browser" | "device" | "token" | "cli" | "key" | "endpoint";

/// The device sign-ins the daemon starts: ChatGPT's (`_acpmux/connections/chatgpt.device.begin`),
/// Kimi Code's and OpenRouter's (`_acpmux/connections/subscription.begin`, acpmux
/// server/connections.rs `MUX_CONNECTIONS_SUBSCRIPTION_BEGIN`; OpenRouter's is its browser
/// approval, `subscriptions/openrouter.rs`) and Grok Build's own login (the app's `grokDevice`,
/// SettingsModels+ChatGPTDevice.swift). That handler refuses Copilot ("This subscription cannot
/// be connected here"), so a stack never offers it: the form showed, and its Connect always failed.
export const STARTABLE_DEVICE_SIGN_INS: readonly ModelDeviceProvider[] = ["chatgpt", "grok", "kimi", "openrouter"];

export type StackLoginMethod = {
  id: StackLoginMethodId;
  label: string;
  desc: string;
  icon: string;
  /** Key provider id in providerCatalog when `id === "key"`. */
  keyProviderId?: string;
  /** Device sign-in provider when `id === "device"`. */
  deviceProvider?: ModelDeviceProvider;
  /** Account family for in-place browser or CLI accountAdd (`"claude"` or `"codex"`). */
  accountFamily?: "claude" | "codex";
  /** Catalog provider id for fallback setup dialog. */
  catalogId?: string;
};

export type StackConnectionItem = {
  kind: "connection";
  connection: ModelConnection;
  /** Matched acpmux ProviderAccount (carries live 5h usage and default state when available). */
  harnessAccount?: ProviderAccount;
  /** All members in the merged email group (primary first). */
  members?: StackItem[];
  /** Richest plan across merged members. */
  mergedPlan?: string | null;
  /** True if any member in the merged group is enabled. */
  mergedEnabled?: boolean;
  /** True if any member in the merged group is signed in. */
  mergedSignedIn?: boolean;
  /** Plan usage of the row's account (its own, else a merged member's); absent when none was read. */
  usage?: AcpmuxUsageLimits | null;
};

export type StackHarnessAccountItem = {
  kind: "harness-account";
  account: ProviderAccount;
  /** All members in the merged email group (primary first). */
  members?: StackItem[];
  /** Richest plan across merged members. */
  mergedPlan?: string | null;
  /** True if any member in the merged group is enabled. */
  mergedEnabled?: boolean;
  /** True if any member in the merged group is signed in. */
  mergedSignedIn?: boolean;
  /** Plan usage of the row's account (its own, else a merged member's); absent when none was read. */
  usage?: AcpmuxUsageLimits | null;
};

export type StackItem = StackConnectionItem | StackHarnessAccountItem;

export type ProviderStack = {
  id: string;
  name: string;
  mark: CatalogProvider["mark"];
  family?: string;
  catalogId?: string;
  items: StackItem[];
  methods: StackLoginMethod[];
};

type StackDescriptor = {
  id: string;
  name: string;
  mark: CatalogProvider["mark"];
  family?: string;
  catalogId?: string;
};

/** Google's one stack: Antigravity. Gemini CLI logins and Google AI / Vertex keys join it, so the
 * page never shows a separate Gemini stack (Lucas 2026-12-10: "WE WANT ANTIGRAVITY, not gemini"). */
const ANTIGRAVITY: StackDescriptor = {
  id: "antigravity",
  name: "Antigravity",
  mark: { agent: "antigravity" },
  family: "antigravity",
  catalogId: "antigravity",
};

const FAMILY_DESCRIPTORS: Record<string, StackDescriptor> = {
  claude: { id: "claude", name: "Claude Code", mark: { agent: "claude" }, family: "claude", catalogId: "claude" },
  codex: { id: "codex", name: "Codex", mark: { agent: "openai" }, family: "codex", catalogId: "chatgpt" },
  gemini: ANTIGRAVITY,
  antigravity: ANTIGRAVITY,
  grok: { id: "grok", name: "SuperGrok", mark: { agent: "grok" }, family: "grok", catalogId: "grok" },
  copilot: {
    id: "copilot",
    name: "GitHub Copilot",
    mark: { agent: "copilot" },
    family: "copilot",
    catalogId: "copilot",
  },
  "kimi-code": { id: "kimi-code", name: "Kimi Code", mark: { agent: "kimi" }, family: "kimi", catalogId: "kimi-code" },
  openrouter: { id: "openrouter", name: "OpenRouter", mark: { agent: "openrouter" }, catalogId: "openrouter" },
  // Signs in through its own CLI only: no catalog provider, so its stack has no + to add another.
  muse: { id: "muse", name: "Muse Code", mark: { agent: "meta" }, family: "muse" },
};

/** The ids of the built-in provider stacks (`stackById` answers each). */
export const BUILTIN_STACK_IDS: readonly string[] = [...new Set(Object.values(FAMILY_DESCRIPTORS).map(({ id }) => id))];

export function descriptorForConnection(c: ModelConnection): StackDescriptor {
  if (c.kind === "subscription" && c.families.includes("antigravity")) return ANTIGRAVITY;
  // Handle native-login rows before provider fallback (older daemons mapped Antigravity to provider="openai").
  if (c.kind === "native-login") {
    const hint = `${c.id} ${c.label}`.toLowerCase();
    if (
      c.families.includes("antigravity") ||
      c.families.includes("gemini") ||
      hint.includes("antigravity") ||
      hint.includes("gemini")
    ) {
      return ANTIGRAVITY;
    }
    if (c.families.includes("grok") || hint.includes("grok")) return FAMILY_DESCRIPTORS.grok!;
    // Muse Code's own sign-in: the daemon sends it with provider "openai", so it must stop here.
    if (c.families.includes("muse")) return FAMILY_DESCRIPTORS.muse!;
    if (c.families.includes("claude")) return FAMILY_DESCRIPTORS.claude!;
    if (c.families.includes("codex")) return FAMILY_DESCRIPTORS.codex!;
  }
  if (c.kind === "claude-login" || c.kind === "claude-token" || c.provider === "anthropic") {
    return FAMILY_DESCRIPTORS.claude!;
  }
  if (c.kind === "codex-login" || c.kind === "chatgpt-plan" || c.provider === "openai") {
    return FAMILY_DESCRIPTORS.codex!;
  }
  if (c.provider === "openrouter") {
    return FAMILY_DESCRIPTORS.openrouter!;
  }
  if (c.kind === "grok-plan" || c.provider === "xai") {
    return FAMILY_DESCRIPTORS.grok!;
  }
  if (c.kind === "copilot-plan") {
    return FAMILY_DESCRIPTORS.copilot!;
  }
  if (c.kind === "kimi-plan") {
    return FAMILY_DESCRIPTORS["kimi-code"]!;
  }
  if (c.provider === "google" || c.provider === "vertex-express" || c.provider === "antigravity") {
    return ANTIGRAVITY;
  }
  if (c.kind !== "endpoint") {
    if (c.families.includes("claude")) return FAMILY_DESCRIPTORS.claude!;
    if (c.families.includes("codex")) return FAMILY_DESCRIPTORS.codex!;
    if (c.families.includes("antigravity") || c.families.includes("gemini")) return ANTIGRAVITY;
  }
  if (c.endpoint) {
    const preset = endpointPresetId(c.endpoint);
    const catalog = providerById(preset);
    if (catalog && preset !== "endpoint") {
      return {
        id: `endpoint:${preset}`,
        name: providerName(catalog),
        mark: catalog.mark,
        catalogId: preset,
      };
    }
    return {
      id: `endpoint:${c.id}`,
      name: c.label,
      mark: ENDPOINT_MARK,
      catalogId: "endpoint",
    };
  }
  const catalog = providerById(c.provider);
  return {
    id: `provider:${c.provider}`,
    name: catalog ? providerName(catalog) : c.label,
    mark: catalog?.mark ?? { agent: markOf(c) },
    catalogId: catalog?.id,
  };
}

export function methodsForStack(desc: StackDescriptor): StackLoginMethod[] {
  switch (desc.id) {
    case "claude":
      return [
        {
          id: "browser",
          label: "Browser",
          desc: "Sign in with Claude",
          icon: "globe",
          accountFamily: "claude",
          catalogId: "claude",
        },
        {
          id: "token",
          label: "Setup token",
          desc: "Long-lived token",
          icon: "lock",
          catalogId: "claude",
        },
        {
          id: "cli",
          label: "CLI login",
          desc: "Isolated folder",
          icon: "terminal",
          accountFamily: "claude",
        },
        {
          id: "key",
          label: "API key",
          desc: "macOS Keychain",
          icon: "key",
          keyProviderId: "anthropic",
        },
      ];
    case "codex":
      return [
        {
          id: "browser",
          label: "Browser",
          desc: "Sign in with ChatGPT",
          icon: "globe",
          accountFamily: "codex",
          catalogId: "chatgpt",
        },
        {
          id: "device",
          label: "Device code",
          desc: "One-time code",
          icon: "iphone",
          deviceProvider: "chatgpt",
          catalogId: "chatgpt",
        },
        {
          id: "cli",
          label: "CLI login",
          desc: "Isolated folder",
          icon: "terminal",
          accountFamily: "codex",
        },
        {
          id: "key",
          label: "API key",
          desc: "macOS Keychain",
          icon: "key",
          keyProviderId: "openai",
        },
      ];
    case "antigravity":
      return [
        {
          id: "cli",
          label: "Google sign-in",
          desc: "Browser or CLI",
          icon: "globe",
          catalogId: "antigravity",
        },
        {
          id: "key",
          label: "API key",
          desc: "Google AI / Vertex",
          icon: "key",
          keyProviderId: "google",
        },
      ];
    case "grok":
      return [
        {
          id: "device",
          label: "Device code",
          desc: "SuperGrok account",
          icon: "iphone",
          deviceProvider: "grok",
          catalogId: "grok",
        },
        {
          id: "key",
          label: "API key",
          desc: "xAI API key",
          icon: "key",
          keyProviderId: "xai",
        },
      ];
    case "openrouter":
      return [
        {
          id: "device",
          label: "Browser",
          desc: "OpenRouter OAuth",
          icon: "globe",
          deviceProvider: "openrouter",
          catalogId: "openrouter",
        },
        {
          id: "key",
          label: "API key",
          desc: "macOS Keychain",
          icon: "key",
          keyProviderId: "openrouter",
        },
      ];
    case "kimi-code":
      return [
        {
          id: "device",
          label: "Device code",
          desc: "Kimi Code account",
          icon: "iphone",
          deviceProvider: "kimi",
          catalogId: "kimi-code",
        },
      ];
    // No way to add one (STARTABLE_DEVICE_SIGN_INS): a Copilot plan connected before keeps its row.
    case "copilot":
      return [];
    default: {
      const catalog = desc.catalogId ? providerById(desc.catalogId) : undefined;
      if (!catalog || catalog.detectedOnly) return [];
      if (catalog.kind === "api-key") {
        return [
          {
            id: "key",
            label: "API key",
            desc: "macOS Keychain",
            icon: "key",
            keyProviderId: catalog.id,
          },
        ];
      }
      if (catalog.kind === "openai-endpoint") {
        return [
          {
            id: "endpoint",
            label: "Connect",
            desc: "Endpoint credentials",
            icon: "globe",
            catalogId: catalog.id,
          },
        ];
      }
      return [];
    }
  }
}

/** Matches connections to acpmux ProviderAccounts in two passes (exact ID first, then structural family/key) without email stealing. */
function matchHarnessAccounts(
  connections: readonly ModelConnection[],
  accounts: readonly ProviderAccount[],
): { matched: Map<ModelConnection, ProviderAccount>; used: Set<string> } {
  const matched = new Map<ModelConnection, ProviderAccount>();
  const used = new Set<string>();

  const byId = new Map<string, ProviderAccount>();
  const claudeBuiltins: ProviderAccount[] = [];
  const codexBuiltins: ProviderAccount[] = [];
  const openrouterKeys: ProviderAccount[] = [];
  for (let i = 0; i < accounts.length; i += 1) {
    const a = accounts[i]!;
    if (!byId.has(a.id)) byId.set(a.id, a);
    if (a.family === "claude" && a.builtin) claudeBuiltins.push(a);
    else if (a.family === "codex" && a.builtin) codexBuiltins.push(a);
    else if (a.family === "openrouter" && a.key === true) openrouterKeys.push(a);
  }

  // Pass 1: exact ID matches across all connections so structural rules never steal another row's account.
  for (let i = 0; i < connections.length; i += 1) {
    const c = connections[i]!;
    const hit = byId.get(c.id);
    if (hit && !used.has(hit.id)) {
      matched.set(c, hit);
      used.add(hit.id);
    }
  }

  // Pass 2: structural matches for built-in CLI logins and OpenRouter API keys.
  let claudeIdx = 0;
  let codexIdx = 0;
  let openrouterIdx = 0;
  for (let i = 0; i < connections.length; i += 1) {
    const c = connections[i]!;
    if (matched.has(c)) continue;
    let found: ProviderAccount | undefined;
    if (c.kind === "claude-login") {
      while (claudeIdx < claudeBuiltins.length && used.has(claudeBuiltins[claudeIdx]!.id)) claudeIdx += 1;
      if (claudeIdx < claudeBuiltins.length) found = claudeBuiltins[claudeIdx++]!;
    } else if (c.kind === "codex-login") {
      while (codexIdx < codexBuiltins.length && used.has(codexBuiltins[codexIdx]!.id)) codexIdx += 1;
      if (codexIdx < codexBuiltins.length) found = codexBuiltins[codexIdx++]!;
    } else if (c.provider === "openrouter" && c.kind === "api-key") {
      while (openrouterIdx < openrouterKeys.length && used.has(openrouterKeys[openrouterIdx]!.id)) openrouterIdx += 1;
      if (openrouterIdx < openrouterKeys.length) found = openrouterKeys[openrouterIdx++]!;
    }
    if (found) {
      matched.set(c, found);
      used.add(found.id);
    }
  }

  return { matched, used };
}

/** Groups ModelConnections and any additional shadow-home ProviderAccounts into ordered provider stacks. */
export function buildProviderStacks(
  connections: readonly ModelConnection[],
  harnessAccounts: readonly ProviderAccount[] | null | undefined,
  nativeUsage?: Readonly<Record<string, AcpmuxUsageLimits | null>> | null,
): ProviderStack[] {
  const accounts = harnessAccounts ?? [];
  const { matched: matchedAccounts, used: usedAccounts } = matchHarnessAccounts(connections, accounts);
  const map = new Map<string, ProviderStack>();

  const ensureStack = (desc: StackDescriptor): ProviderStack => {
    const existing = map.get(desc.id);
    if (existing) return existing;
    const stack: ProviderStack = {
      ...desc,
      items: [],
      methods: methodsForStack(desc),
    };
    map.set(desc.id, stack);
    return stack;
  };

  for (const connection of connections) {
    const matched = matchedAccounts.get(connection);
    const isBuiltin = connection.kind === "claude-login" || connection.kind === "codex-login";
    if (isBuiltin && !connection.signedIn && !connection.enabled) continue;
    const desc = descriptorForConnection(connection);
    const stack = ensureStack(desc);
    stack.items.push({ kind: "connection", connection, harnessAccount: matched });
  }

  // Surface any extra acpmux shadow-home accounts (e.g. added via Browser or CLI login) under their stack.
  for (const account of accounts) {
    if (usedAccounts.has(account.id)) continue;
    if (account.builtin && !account.signedIn && !account.enabled) continue;
    const desc = FAMILY_DESCRIPTORS[account.family];
    if (!desc) continue;
    const stack = ensureStack(desc);
    stack.items.push({ kind: "harness-account", account });
  }

  for (const stack of map.values()) {
    const groups = dedupeAccountsByEmail<StackItem>(
      stack.items.map((item) => {
        if (item.kind === "connection") {
          const { connection, harnessAccount } = item;
          const mergeable =
            connection.kind !== "api-key" && connection.kind !== "endpoint" && connection.kind !== "claude-token";
          return {
            item,
            scope: stack.id,
            mergeable,
            email: connection.email ?? harnessAccount?.email ?? null,
            signedIn: connection.signedIn || connection.kind === "endpoint",
            enabled: connection.enabled,
            healthy: connection.signedIn && connection.signInReason !== "keychain_other_build",
            active: Boolean(harnessAccount?.default || connection.defaultFor.length > 0),
            builtin: connection.kind === "claude-login" || connection.kind === "codex-login",
            richness: harnessAccount ? 2 : 1,
            plan: harnessAccount?.plan ?? connection.plan,
          };
        }
        const { account } = item;
        return {
          item,
          scope: stack.id,
          mergeable: account.key !== true,
          email: account.email ?? null,
          signedIn: account.signedIn,
          enabled: account.enabled,
          healthy: account.signedIn,
          active: Boolean(account.default),
          builtin: account.builtin,
          richness: 0,
          plan: account.plan,
        };
      }),
    );

    // A member's usage only while it is signed in: usage read before a sign-out belongs to no one.
    const usageOf = (item: StackItem): AcpmuxUsageLimits | null | undefined =>
      item.kind === "connection"
        ? item.connection.signedIn
          ? (item.harnessAccount?.usage ?? nativeUsage?.[item.connection.id])
          : undefined
        : item.account.signedIn
          ? item.account.usage
          : undefined;
    stack.items = groups.map((group) => {
      let usage: AcpmuxUsageLimits | null = null;
      for (let i = 0; i < group.members.length; i += 1) {
        const candidate = usageOf(group.members[i]!);
        if (candidate?.windows?.length) {
          usage = candidate;
          break;
        }
      }
      return {
        ...group.primary,
        members: group.members,
        mergedPlan: group.bestPlan,
        mergedEnabled: group.anyEnabled,
        mergedSignedIn: group.anySignedIn,
        usage,
      };
    });
  }

  return [...map.values()];
}

/** Extracts the primary session/5-hour used percentage (0..100) from an account's usage limits, if reported. */
export function fiveHourUsagePercent(account: ProviderAccount | undefined): number | null {
  const windows = account?.usage?.windows;
  if (!account?.signedIn || !windows?.length) return null;
  const session = windows.find((w) => w.id === "session") ?? windows[0];
  if (!session || !Number.isFinite(session.usedPercent)) return null;
  return Math.round(Math.min(100, Math.max(0, session.usedPercent)));
}

/** Maps a Connect picker catalog id to a provider stack id and preferred login method, when applicable. */
export function stackRouteForCatalogId(catalogId: string): { stackId: string; methodId?: StackLoginMethodId } | null {
  switch (catalogId) {
    case "claude":
    case "claude-login":
      return { stackId: "claude", methodId: "browser" };
    case "anthropic":
      return { stackId: "claude", methodId: "key" };
    case "chatgpt":
    case "codex-login":
      return { stackId: "codex", methodId: "browser" };
    case "openai":
      return { stackId: "codex", methodId: "key" };
    case "gemini":
    case "gemini-login":
      return { stackId: "antigravity", methodId: "cli" };
    case "google":
    case "vertex-express":
      return { stackId: "antigravity", methodId: "key" };
    case "antigravity":
    case "antigravity-login":
      return { stackId: "antigravity", methodId: "cli" };
    case "grok":
      return { stackId: "grok", methodId: "device" };
    case "xai":
      return { stackId: "grok", methodId: "key" };
    case "openrouter":
      return { stackId: "openrouter", methodId: "device" };
    case "kimi-code":
      return { stackId: "kimi-code", methodId: "device" };
    default:
      return null;
  }
}

/** Descriptor for a built-in provider stack id (used when opening a unified multi-method dialog). */
export function stackById(id: string): ProviderStack | undefined {
  const desc = FAMILY_DESCRIPTORS[id];
  if (!desc) return undefined;
  return { ...desc, items: [], methods: methodsForStack(desc) };
}

/** Short plan or credential-type caption for a connection inside a provider stack. */
/** A stack row's plan line: the plan, else what the sign-in is; nothing for a subscription whose plan is unknown. */
export function connectionMethodLabel(connection: ModelConnection, plan?: string | null): string | undefined {
  switch (connection.kind) {
    case "api-key":
      return "API key";
    case "endpoint":
      return "Endpoint";
    case "claude-login":
    case "codex-login":
    case "claude-token":
    case "chatgpt-plan":
    case "grok-plan":
    case "copilot-plan":
    case "kimi-plan":
    case "subscription":
      return plan || undefined;
    // A CLI's own sign-in: Antigravity and Gemini CLI name no plan, only the Google account.
    case "native-login":
      return (
        plan ||
        (connection.provider === "antigravity" || connection.provider === "gemini" ? "Google account" : undefined)
      );
  }
}
