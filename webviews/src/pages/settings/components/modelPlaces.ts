// Settings > Models lists every model connection the person has set up, wherever it serves chats, and says where on
// each row the same way (Local, Cloud, Both). The person: "these are not all of the models we have chosen ... Models
// should show which are set up locally and which in the cloud, and which by both, the same way."
//
// Two sources make up the list. acpmux's connections (`_acpmux/connections`) are this Mac's routes: each serves this
// Mac's chats, and `servesCloud` says whether it also serves Cloud chats. The sign-ins on the person's Cloud machine
// (Claude Code, Antigravity, Gemini CLI there) are not acpmux routes: the host reports each one's state
// (`cloudClaudeLogin`, `cloudAntigravityLogin`, `cloudGeminiLogin`) and they serve Cloud chats only. Models drew only
// the first source and Cloud drew its own copy of the second, so a model set up only on the Cloud machine was missing
// from Models and no row said where it worked. Both cards now take their rows from here.
import type { ClaudeLogin, ModelConnection, ModelsState } from "../ops";
import type { StackItem } from "./modelStacks";

/** Where a connection serves chats: this Mac's only, Cloud's only, or both. */
export type ModelPlace = "local" | "cloud" | "both";

const CLAUDE_CLOUD_LOGIN = "claude-cloud-login";
const GOOGLE_CLOUD_LOGINS = [
  ["antigravity", "Antigravity", "cloudAntigravityLogin"],
  ["gemini", "Gemini", "cloudGeminiLogin"],
] as const;
const CLOUD_MACHINE_LOGIN_IDS: ReadonlySet<string> = new Set([
  CLAUDE_CLOUD_LOGIN,
  ...GOOGLE_CLOUD_LOGINS.map(([agent]) => `${agent}-cloud-login`),
]);

/**
 * The sign-ins on the person's Cloud machine, as rows. `claudeLogin` is the Claude Code one to show: the Cloud card
 * passes the one its visit names, none while a link names another machine; Models passes the host's.
 */
export function cloudMachineLogins(
  models: ModelsState | null | undefined,
  claudeLogin: ClaudeLogin | undefined,
): ModelConnection[] {
  if (!models) return [];
  const row = (id: string, kind: ModelConnection["kind"], provider: string, family: string, label: string) => ({
    id,
    kind,
    provider,
    families: [family],
    label,
    signedIn: true,
    servesCloud: true,
    enabled: true,
    email: null,
    plan: null,
    defaultFor: [],
  });
  // A failed sign-in attempt on a machine that is still signed in keeps its row (the attempt's error shows on it).
  const claude =
    !!claudeLogin?.machine &&
    (claudeLogin.phase === "connected" || (claudeLogin.phase === "failed" && !!claudeLogin.signedIn));
  return [
    ...(claude ? [row(CLAUDE_CLOUD_LOGIN, "claude-login", "anthropic", "claude", "Claude Code")] : []),
    ...GOOGLE_CLOUD_LOGINS.filter(([, , key]) => {
      const login = models[key];
      return login?.phase === "connected" && !!login.machine;
    }).map(([agent, label]) => row(`${agent}-cloud-login`, "subscription", "google", agent, label)),
  ];
}

/** Where `connection` serves chats now. A Cloud machine's sign-in serves Cloud only; every acpmux route serves this
 * Mac, and Cloud too while `servesCloud` (a route turned off for Cloud is this Mac's until it is turned back on). */
export function modelPlace(connection: ModelConnection): ModelPlace {
  if (isCloudMachineLogin(connection)) return "cloud";
  return connection.servesCloud ? "both" : "local";
}

/** Whether `connection` is a sign-in on the person's Cloud machine (not an acpmux route). */
export function isCloudMachineLogin(connection: Pick<ModelConnection, "id">): boolean {
  return CLOUD_MACHINE_LOGIN_IDS.has(connection.id);
}

/**
 * Where a Models stack row serves chats. A row stands for every account of one email (modelStacks.ts merges them):
 * a Codex CLI login (this Mac) and a ChatGPT plan of the same email (this Mac and Cloud) are one row that serves both.
 * An account acpmux added on this Mac (a harness account) serves this Mac's chats only.
 */
export function stackItemPlace(item: StackItem): ModelPlace {
  let local = false;
  let cloud = false;
  for (const member of item.members?.length ? item.members : [item]) {
    const place = member.kind === "connection" ? modelPlace(member.connection) : "local";
    local ||= place !== "cloud";
    cloud ||= place !== "local";
  }
  return local && cloud ? "both" : cloud ? "cloud" : "local";
}

/** Settings > Models' one list: acpmux's routes in the person's order, the CLIs' own sign-ins on this Mac, then the
 * Cloud machine's sign-ins. */
export function allModelConnections(models: ModelsState | null | undefined): ModelConnection[] {
  const connections = models?.personal.connections ?? [];
  return [
    ...connections.filter((c) => c.kind !== "native-login"),
    ...connections.filter((c) => c.kind === "native-login"),
    ...cloudMachineLogins(models, models?.cloudClaudeLogin),
  ];
}
