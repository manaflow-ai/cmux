import { describe, expect, test } from "bun:test";
import { mergePickerAccounts, readChatAccounts } from "./chatAccounts";

describe("readChatAccounts", () => {
  test("filters materialized built-ins out of accounts while keeping all ids and capturing builtin metadata", () => {
    const parsed = readChatAccounts({
      family: "codex",
      routes: [
        {
          id: "codex-login",
          name: "Codex CLI login",
          kind: "codex-login",
          email: "lucas@cmux.dev",
          signedIn: true,
          enabled: true,
          plan: "plus",
          serves: true,
        },
        {
          id: "chatgpt-2",
          name: "ChatGPT 2",
          kind: "direct-subscription",
          email: "lucas@cmux.dev",
          signedIn: true,
          enabled: true,
          serves: true,
        },
        {
          id: "disabled-key",
          name: "Disabled key",
          kind: "direct-api-key",
          enabled: false,
          serves: true,
        },
        {
          id: "claude-work",
          name: "Claude Work",
          kind: "direct-subscription",
          serves: false,
        },
      ],
      active: null,
    });

    // All route IDs (including codex-login, disabled, and other-family) stay in `ids` to prevent collisions.
    expect(parsed.ids).toEqual(["codex-login", "chatgpt-2", "disabled-key", "claude-work"]);
    // Materialized built-ins and disabled non-active routes are excluded from `accounts`.
    expect(parsed.accounts.map((a) => a.id)).toEqual(["chatgpt-2"]);
    expect(parsed.accounts[0]).toMatchObject({
      id: "chatgpt-2",
      email: "lucas@cmux.dev",
      signedIn: true,
      enabled: true,
    });
    expect(parsed.builtins?.codex).toEqual({
      email: "lucas@cmux.dev",
      signedIn: true,
      enabled: true,
      plan: "plus",
    });
  });

  test("keeps a disabled route in accounts when it is currently active", () => {
    const parsed = readChatAccounts({
      family: "claude",
      routes: [
        { id: "disabled-active", name: "Old Key", kind: "direct-api-key", enabled: false, serves: true },
        { id: "disabled-other", name: "Other Key", kind: "direct-api-key", enabled: false, serves: true },
      ],
      active: { routeId: "disabled-active", scope: "chat" },
    });
    expect(parsed.accounts.map((a) => a.id)).toEqual(["disabled-active"]);
    expect(parsed.active).toBe("disabled-active");
  });

  test("resolves family routes and family/global bindings when called without sessionId", () => {
    const parsed = readChatAccounts(
      {
        routes: [
          { id: "claude-2", name: "Claude 2", kind: "direct-subscription", families: ["claude"], enabled: true },
          { id: "codex-2", name: "Codex 2", kind: "chatgpt-plan", families: ["codex"], enabled: true },
          { id: "codex-off", name: "Codex Off", kind: "direct-api-key", families: ["codex"], enabled: false },
        ],
        bindings: { families: { codex: "codex-2", claude: "claude-2" } },
        active: null,
        family: null,
      },
      "codex",
    );
    expect(parsed.family).toBe("codex");
    expect(parsed.active).toBe("codex-2");
    expect(parsed.scope).toBe("family");
    expect(parsed.accounts.map((a) => a.id)).toEqual(["codex-2"]);
    expect(parsed.ids).toEqual(["claude-2", "codex-2", "codex-off"]);
  });

  test("treats antigravity-login as a materialized built-in while keeping secondary Antigravity accounts", () => {
    const parsed = readChatAccounts(
      {
        routes: [
          {
            id: "antigravity-login",
            name: "Antigravity login",
            kind: "antigravity-login",
            families: ["antigravity"],
            email: "primary@gmail.com",
            signedIn: true,
            enabled: true,
          },
          {
            id: "antigravity-2",
            name: "Antigravity 2",
            kind: "direct-subscription",
            families: ["antigravity"],
            email: "second@gmail.com",
            signedIn: true,
            enabled: true,
          },
        ],
        bindings: { families: { antigravity: "antigravity-2" } },
        active: null,
        family: null,
      },
      "antigravity",
    );
    expect(parsed.family).toBe("antigravity");
    expect(parsed.active).toBe("antigravity-2");
    expect(parsed.accounts.map((a) => a.id)).toEqual(["antigravity-2"]);
    expect(parsed.builtins?.antigravity).toEqual({
      email: "primary@gmail.com",
      signedIn: true,
      enabled: true,
    });
  });
});

describe("mergePickerAccounts", () => {
  test("merges CLI login and subscription sharing the same email into one row and prefers healthiest working method", () => {
    const groups = mergePickerAccounts({
      list: {
        family: "codex",
        active: "work-other",
        builtins: { codex: { email: "lucas@cmux.dev", signedIn: true } },
        accounts: [
          {
            id: "chatgpt-broken",
            name: "ChatGPT 2",
            kind: "direct-subscription",
            email: "LUCAS@cmux.dev",
            signedIn: false,
            enabled: true,
          },
          {
            id: "work-other",
            name: "Work",
            kind: "direct-subscription",
            email: "work@acme.com",
            signedIn: true,
            enabled: true,
          },
          {
            id: "api-key-same-email",
            name: "API key",
            kind: "direct-api-key",
            email: "lucas@cmux.dev",
            signedIn: true,
            enabled: true,
          },
        ],
      },
      scope: "codex",
      accountEmails: {},
      builtinSignedIn: true,
      includeBuiltin: true,
    });

    // Built-in + chatgpt-broken merge into ONE lucas@cmux.dev row; work-other and api-key stay separate.
    expect(groups).toHaveLength(3);
    const lucasGroup = groups.find((g) => g.email === "lucas@cmux.dev")!;
    expect(lucasGroup.members).toHaveLength(2);
    // Built-in is signedIn=true while chatgpt-broken is signedIn=false, so primary is built-in (routeId: null).
    expect(lucasGroup.primary.routeId).toBeNull();

    // API key with the same email is never merged.
    const apiGroup = groups.find((g) => g.primary.routeId === "api-key-same-email")!;
    expect(apiGroup.email).toBeNull();
    expect(apiGroup.members).toHaveLength(1);
  });

  // Settings stores the email it showed for an account. A setup token's email is the login of
  // its organization on this Mac, which can sign out: the picker shows only what the daemon says.
  test("a setup token never takes an email Settings stored for it", () => {
    const accounts = [
      { id: "claude-token", name: "Claude Code token", kind: "claude-token", signedIn: true, enabled: true },
      { id: "claude-2", name: "Claude 2", kind: "direct-subscription", signedIn: true, enabled: true },
    ];
    const groups = mergePickerAccounts({
      list: { family: "claude", active: "claude-token", accounts },
      scope: "claude",
      accountEmails: { "claude-token": "old@cmux.dev", "claude-2": "work@cmux.dev" },
      builtinSignedIn: false,
      includeBuiltin: false,
    });
    const emailOf = (id: string) => groups.find((g) => g.primary.routeId === id)!.primary.email;
    expect(emailOf("claude-token")).toBeUndefined();
    expect(emailOf("claude-2")).toBe("work@cmux.dev");
  });

  test("picks signed-in subscription over signed-out built-in when sharing an email", () => {
    const groups = mergePickerAccounts({
      list: {
        family: "codex",
        active: "work-other",
        builtins: { codex: { email: "lucas@cmux.dev", signedIn: false } },
        accounts: [
          {
            id: "chatgpt-ok",
            name: "ChatGPT 2",
            kind: "chatgpt-plan",
            email: "lucas@cmux.dev",
            signedIn: true,
            enabled: true,
          },
          {
            id: "work-other",
            name: "Work",
            kind: "direct-subscription",
            email: "work@acme.com",
            signedIn: true,
            enabled: true,
          },
        ],
      },
      scope: "codex",
      accountEmails: {},
      builtinSignedIn: false,
      includeBuiltin: true,
    });

    const lucasGroup = groups.find((g) => g.email === "lucas@cmux.dev")!;
    expect(lucasGroup.primary.routeId).toBe("chatgpt-ok");
  });
});
