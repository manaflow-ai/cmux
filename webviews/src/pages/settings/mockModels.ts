// l10n-allow-file: fixture data (sample addresses, machine and team names), not shipped UI.
// Fixture states of Settings > Models (ModelsCard.tsx) as the app's `cmux.settings.models.state`
// answers them (cmux-tui/docs/model-connections.md), and the mock host's answer to the card's gestures.
import type { ModelConnection, ModelMoveRow, ModelsRun, ModelsState } from "./ops";

const codexLogin: ModelConnection = {
  id: "codex-login",
  kind: "codex-login",
  provider: "openai",
  families: ["codex"],
  label: "ChatGPT (Codex CLI login)",
  email: "alex@example.com",
  plan: "pro",
  signedIn: true,
  enabled: true,
  defaultFor: ["codex"],
  servesCloud: false,
};

const claudeLogin: ModelConnection = {
  id: "claude-login",
  kind: "claude-login",
  provider: "anthropic",
  families: ["claude"],
  label: "Claude Code login",
  email: "alex@example.com",
  plan: "max",
  signedIn: true,
  enabled: true,
  defaultFor: ["claude"],
  servesCloud: false,
};

const chatgptPlan: ModelConnection = {
  id: "chatgpt",
  credentialInstance: "fixture-chatgpt",
  kind: "chatgpt-plan",
  provider: "openai",
  families: ["codex"],
  label: "ChatGPT plan (alex@work.example.com)",
  email: "alex@work.example.com",
  plan: "plus",
  signedIn: true,
  enabled: true,
  defaultFor: [],
  servesCloud: true,
};

const claudeToken: ModelConnection = {
  id: "claude-token",
  credentialInstance: "fixture-claude-token",
  kind: "claude-token",
  provider: "anthropic",
  families: ["claude"],
  label: "Claude Code token",
  email: null,
  plan: null,
  signedIn: true,
  enabled: true,
  defaultFor: [],
  servesCloud: true,
};

const openrouterKey: ModelConnection = {
  id: "openrouter-key",
  credentialInstance: "fixture-openrouter",
  kind: "api-key",
  provider: "openrouter",
  families: ["claude", "codex"],
  label: "OpenRouter API key",
  email: null,
  plan: null,
  signedIn: true,
  enabled: false,
  defaultFor: [],
  servesCloud: false,
  canServeCloud: false,
  canCheckAccess: true,
  canReplaceKey: true,
};

const empty: ModelsState = {
  connectionTools: true,
  personal: { connections: [], spread: true, available: true },
  organization: { team: null, canEdit: false, keys: [] },
  members: null,
  chatgpt: { attempt: null, error: null },
};

const grokLogin: ModelConnection = {
  id: "grok-cli",
  kind: "native-login",
  provider: "xai",
  families: ["grok"],
  label: "Grok CLI",
  email: null,
  plan: null,
  signedIn: true,
  enabled: true,
  defaultFor: [],
  servesCloud: false,
};

const googleKey: ModelConnection = {
  id: "google-key",
  credentialInstance: "fixture-google",
  kind: "api-key",
  provider: "google",
  families: ["gemini"],
  cloudFamilies: ["gemini", "antigravity"],
  label: "Google AI API key",
  email: null,
  plan: null,
  signedIn: true,
  enabled: true,
  defaultFor: [],
  servesCloud: true,
};

/** acpmux's Local | Cloud rows (`server/connections/moves.rs`) for `places`' connections, in its order. */
const placesRows: ModelMoveRow[] = [
  {
    family: "codex",
    local: ["chatgpt"],
    cloud: ["chatgpt"],
    toCloud: { ok: false, reason: "plan_stays" },
    toLocal: { ok: true },
  },
  {
    family: "claude",
    local: ["claude-login", "claude-token"],
    cloud: ["claude-token"],
    toCloud: { ok: true },
    toLocal: { ok: true },
  },
  { family: "grok", local: ["grok-cli"], cloud: [], toCloud: { ok: false, reason: "mac_only" }, toLocal: { ok: true } },
  { family: "gemini", local: ["google-key"], cloud: ["google-key"], toCloud: { ok: true }, toLocal: { ok: true } },
  {
    family: "antigravity",
    local: [],
    cloud: ["google-key"],
    toCloud: { ok: true },
    toLocal: { ok: false, reason: "none" },
  },
];

const macLogins: ModelsState = {
  connectionTools: true,
  personal: {
    connections: [codexLogin, claudeLogin, chatgptPlan, claudeToken, openrouterKey],
    spread: true,
    available: true,
  },
  organization: {
    team: { id: "team-acme", name: "Acme" },
    canEdit: true,
    keys: [
      { agent: "claude", set: true, last4: "abcd" },
      { agent: "codex", set: false, last4: null },
    ],
  },
  members: { ownConnections: true, chooseRunout: false, canEdit: true },
  chatgpt: { attempt: null, error: null },
};

/** Model connection states: only this Mac's CLI logins (healthy here, nothing
 * for Cloud), a Claude Code token, and a ChatGPT plan. */
const personalOnly = (connections: ModelConnection[]): ModelsState => ({
  ...empty,
  personal: { connections, spread: true, available: true },
});
const macOnly = personalOnly([codexLogin, claudeLogin]);
const claudeForCloud = personalOnly([codexLogin, claudeLogin, claudeToken]);
const chatgptForCloud = personalOnly([codexLogin, claudeLogin, chatgptPlan]);
const chatgptSignedOut = personalOnly([codexLogin, claudeLogin, { ...chatgptPlan, signedIn: false }]);
const chatgptOff = personalOnly([codexLogin, claudeLogin, { ...chatgptPlan, enabled: false }]);
/** The reported duplicate (cmux-next routes `chatgpt` and `chatgpt-2`): the retired token-sharing
 * client's signed-out "ChatGPT plan" row beside the same account's later sign-in, and a setup token. */
const cloudDuplicates = personalOnly([
  {
    ...chatgptPlan,
    id: "chatgpt-2",
    credentialInstance: "fixture-chatgpt-2",
    label: "ChatGPT (alex@work.example.com)",
    plan: "pro",
  },
  { ...chatgptPlan, signedIn: false, plan: null },
  claudeToken,
]);

export function mockChatGPTDevice(
  expiresAt = Math.floor(Date.now() / 1000) + 900,
  provider?: ModelsState["deviceProvider"],
) {
  return {
    phase: "waiting",
    userCode: provider === "openrouter" ? "" : "MOCK-1234",
    verificationURL:
      provider === "grok"
        ? "https://accounts.x.ai/oauth2/device"
        : provider === "copilot"
          ? "https://github.com/login/device"
          : provider === "kimi"
            ? "https://www.kimi.ai/code/authorize_device"
            : provider === "openrouter"
              ? ""
              : "https://auth.openai.com/codex/device",
    expiresAt,
  } as const;
}

export const chatgptDeviceError = (error: string): ModelsState => ({
  ...macOnly,
  chatgptDevice: { phase: "failed", error },
});

export const mockModels = {
  empty,
  macLogins,
  /** The Local | Cloud table: a Codex chat on its ChatGPT plan, Claude both ways, a Mac-only Grok CLI, a Google key
   * serving Gemini both ways and Antigravity on Cloud only (rows as acpmux's `moves.rs` builds them). */
  places: {
    ...macLogins,
    personal: {
      ...macLogins.personal,
      connections: [{ ...chatgptPlan, label: "ChatGPT plan" }, claudeLogin, claudeToken, grokLogin, googleKey],
    },
    moves: placesRows,
  } satisfies ModelsState,
  macOnly,
  signedOut: personalOnly([codexLogin, claudeLogin].map((c) => ({ ...c, signedIn: false }))),
  claudeTokenOnly: personalOnly([claudeToken]),
  /** A Cloud setup token past its expiry (its row warns and offers Update token). */
  claudeTokenExpired: personalOnly([{ ...claudeToken, label: "Austin Token", expiresAt: 1_700_000_000 }]),
  claudeApproving: { ...macOnly, cloudClaudeLogin: { phase: "approving", error: null } },
  claudeCode: { ...macOnly, cloudClaudeLogin: { phase: "code", error: null } },
  claudeCancelling: { ...macOnly, cloudClaudeLogin: { phase: "cancelling", error: null } },
  claudeTimedOut: { ...macOnly, cloudClaudeLogin: { phase: "failed", error: "expired" } },
  claudeFailed: { ...claudeForCloud, cloudClaudeLogin: { phase: "failed", error: "failed" } },
  claudeMissing: { ...macOnly, cloudClaudeLogin: { phase: "disabled", error: "cli_missing" } },
  claudeMacOnly: personalOnly([claudeLogin]),
  claudeForCloud,
  chatgptForCloud,
  chatgptSignedOut,
  cloudDuplicates,
  chatgptOff,
  chatgptPending: { ...macLogins, chatgpt: { attempt: "attempt-1", error: null } },
  chatgptError: { ...macLogins, chatgpt: { attempt: null, error: "no_chatgpt_account" } },
  claudeStarting: { ...macOnly, claudeToken: { attempt: "claude-1", phase: "starting", error: null } },
  claudeSigningIn: { ...macOnly, claudeToken: { attempt: "claude-1", phase: "signing_in", error: null } },
  claudeSaving: { ...macOnly, claudeToken: { attempt: "claude-1", phase: "saving", error: null } },
  claudeError: {
    ...macOnly,
    claudeToken: { attempt: null, phase: null, error: "The Claude sign-in page closed before you signed in." },
  },
  member: {
    ...macLogins,
    organization: { ...macLogins.organization, canEdit: false, keys: [{ agent: "claude", set: true, last4: null }] },
    members: { ownConnections: true, chooseRunout: false, canEdit: false },
  },
} satisfies Record<string, ModelsState>;

/** The mock host's answer to one gesture, like the app's: refusals throw with the host's text. */
export function runMockModels(state: ModelsState, run: ModelsRun): ModelsState {
  const connections = state.personal.connections;
  const personal = (next: Partial<ModelsState["personal"]>): ModelsState => ({
    ...state,
    personal: { ...state.personal, ...next },
  });
  const find = (id: string) => {
    const found = connections.find((connection) => connection.id === id);
    if (!found) throw new Error(`unknown connection ${id}`);
    return found;
  };
  switch (run.action) {
    case "order": {
      for (const id of run.ids) find(id);
      const listed = run.ids.map(find);
      return personal({ connections: [...listed, ...connections.filter((c) => !run.ids.includes(c.id))] });
    }
    case "spread":
      return personal({ spread: run.on });
    case "enable":
      find(run.id);
      return personal({ connections: connections.map((c) => (c.id === run.id ? { ...c, enabled: run.on } : c)) });
    case "rename":
      if ((find(run.id).credentialInstance ?? null) !== run.instance)
        throw new Error("the connection changed while it was open");
      return personal({ connections: connections.map((c) => (c.id === run.id ? { ...c, label: run.name } : c)) });
    case "checkAccess":
      return state;
    case "remove": {
      const found = find(run.id);
      if (found.kind === "codex-login" || found.kind === "claude-login")
        throw new Error(`${run.id} is the CLI's own login: sign out in the CLI, or turn it off`);
      if ((found.credentialInstance ?? null) !== run.instance)
        throw new Error("the connection changed while it was open");
      return personal({ connections: connections.filter((c) => c.id !== run.id) });
    }
    case "connectChatGPT":
      return { ...state, chatgpt: { attempt: "attempt-mock", error: null } };
    case "cancelChatGPT":
      return { ...state, chatgpt: { attempt: null, error: null } };
    case "connectChatGPTDevice":
      return {
        ...state,
        deviceProvider: run.provider ?? "chatgpt",
        deviceRegion: run.region,
        deviceTarget: run.id,
        chatgptDevice: mockChatGPTDevice(undefined, run.provider),
      };
    case "openChatGPTDevice":
      return state;
    case "connectClaudeToken":
      // The app's run starts on the sign-in page; `advanceMockClaudeToken` walks it on.
      return { ...state, claudeToken: { attempt: "claude-mock", phase: "starting", error: null } };
    case "cancelClaudeToken":
      return { ...state, claudeToken: { attempt: null, phase: null, error: null } };
    case "claudeSetupToken":
      // The app opens a terminal tab running `claude setup-token`; the state does not change.
      return state;
    case "cancelChatGPTDevice":
      return { ...state, chatgptDevice: { phase: "idle" } };
    case "setCloud": {
      const connection = find(run.id);
      if (connection.credentialInstance !== run.instance || connection.keyRevision !== run.keyRevision)
        throw new Error("the connection changed while it was open");
      if (connection.kind !== "api-key" || !(connection.canServeCloud ?? connection.servesCloud))
        throw new Error("setCloud needs an eligible API-key connection");
      return personal({
        connections: connections.map((c) => (c.id === run.id ? { ...c, servesCloud: run.on } : c)),
      });
    }
    case "closeKeyPage":
    case "checkClaudeLogin":
      return state;
    case "connectClaude":
      if (run.cloud) return { ...state, cloudClaudeLogin: { phase: "preparing", error: null, machine: run.machine } };
      return { ...state, claudeLogin: { phase: "approving", error: null } };
    case "finishClaudeLogin":
      return { ...state, [run.cloud ? "cloudClaudeLogin" : "claudeLogin"]: { phase: "approving", error: null } };
    case "cancelClaudeLogin":
    case "signOutClaude":
      return { ...state, [run.cloud ? "cloudClaudeLogin" : "claudeLogin"]: { phase: "idle", error: null } };
    case "addKey": {
      if (!run.key.trim()) throw new Error("a key is required");
      if (run.replace) {
        const connection = find(run.replace);
        if (
          !connection.canReplaceKey ||
          connection.provider !== run.provider ||
          !run.replaceInstance ||
          connection.credentialInstance !== run.replaceInstance
        )
          throw new Error("replacement needs a matching API-key connection");
        return personal({
          connections: connections.map((c) =>
            c.id === run.replace ? { ...c, signedIn: true, keyRevision: crypto.randomUUID() } : c,
          ),
        });
      }
      const provider = KEY_PROVIDERS[run.provider];
      const launch = { google: "gemini", "vertex-express": "gemini", xai: "grok" }[run.provider as string];
      const canServeCloud = run.provider !== "openrouter";
      // The key itself never lands in the state: the app keeps it in the Keychain.
      const added: ModelConnection = {
        id: nextId(`${run.provider}-key`, connections),
        credentialInstance: crypto.randomUUID(),
        keyRevision: canServeCloud ? crypto.randomUUID() : undefined,
        kind: "api-key",
        provider: run.provider,
        families: [...provider.families],
        label: run.label?.trim() || provider.label,
        email: null,
        plan: null,
        signedIn: true,
        enabled: true,
        defaultFor: [],
        servesCloud: canServeCloud && run.servesCloud === true,
        canServeCloud,
        cloudFamilies: launch ? [launch] : [...provider.families],
        canCheckAccess: run.provider !== "vertex-express",
        launchHarness: launch,
        canReplaceKey: true,
      };
      return personal({ connections: [...connections, added] });
    }
    case "addClaudeToken": {
      const id = nextId("claude-token", connections);
      const added = {
        ...claudeToken,
        id,
        credentialInstance: crypto.randomUUID(),
        label: run.label?.trim() || claudeToken.label,
      };
      if (!run.replacement) return personal({ connections: [...connections, added] });
      const replacing = find(run.replacement.id);
      if (replacing.kind !== "claude-token" || replacing.credentialInstance !== run.replacement.instance)
        throw new Error("the connection changed while it was open");
      return personal({ connections: connections.map((row) => (row === replacing ? added : row)) });
    }
    case "checkGoogleLogin":
    case "connectGoogleLogin":
    case "finishGoogleLogin":
    case "cancelGoogleLogin":
    case "signOutGoogleLogin":
      return state;
    case "orgKey": {
      if (!state.organization.canEdit) throw new Error("only owners and admins change the team's keys");
      const last4 = run.key ? run.key.slice(-4) : null;
      const others = state.organization.keys.filter((key) => key.agent !== run.agent);
      const keys = [...others, { agent: run.agent, set: run.key !== null, last4 }].sort((a, b) =>
        a.agent.localeCompare(b.agent),
      );
      return { ...state, organization: { ...state.organization, keys } };
    }
    case "members": {
      if (!state.members?.canEdit) throw new Error("only owners and admins change the members policy");
      const { action: _action, ...change } = run;
      return { ...state, members: { ...state.members, ...change } };
    }
  }
}

/** acpmux's API-key providers (connections.rs `PROVIDERS`): the label and families each serves. */
const KEY_PROVIDERS: Record<ModelConnection["provider"], { label: string; families: readonly string[] }> = {
  anthropic: { label: "Anthropic API key", families: ["claude"] },
  openai: { label: "OpenAI API key", families: ["codex"] },
  openrouter: { label: "OpenRouter API key", families: ["claude", "codex"] },
  google: { label: "Google AI API key", families: ["gemini"] },
  "vertex-express": { label: "Vertex AI Express key", families: ["gemini"] },
  xai: { label: "xAI API key", families: ["grok"] },
};

/** acpmux's id for a new route: `base`, then `base-2`, `base-3`, ... (the first one free). */
function nextId(base: string, connections: ModelConnection[]): string {
  const taken = new Set(connections.map((c) => c.id));
  if (!taken.has(base)) return base;
  let number = 2;
  while (taken.has(`${base}-${number}`)) number += 1;
  return `${base}-${number}`;
}

/** The mock app's Connect Claude run, one step on: starting, signing in, saving, then the token saved
 * as a connection (labelled `label`), or with `fail` the error a closed sign-in page leaves. */
export function advanceMockClaudeToken(state: ModelsState, fail = false, label?: string): ModelsState {
  const run = state.claudeToken;
  if (!run?.attempt) return state;
  if (fail)
    return {
      ...state,
      claudeToken: { attempt: null, phase: null, error: "The Claude sign-in page closed before you signed in." },
    };
  if (run.phase === "starting") return { ...state, claudeToken: { ...run, phase: "signing_in" } };
  if (run.phase === "signing_in") return { ...state, claudeToken: { ...run, phase: "saving" } };
  const connections = state.personal.connections;
  const added: ModelConnection = {
    ...claudeToken,
    id: nextId("claude-token", connections),
    label: label?.trim() || "Claude Code token",
  };
  return {
    ...state,
    personal: { ...state.personal, connections: [...connections, added] },
    claudeToken: { attempt: null, phase: null, error: null, saved: true },
  };
}
