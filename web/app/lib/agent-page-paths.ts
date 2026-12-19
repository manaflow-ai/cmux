import { locales } from "../../i18n/routing";
import { comparePages, comparePath } from "./compare-pages";
import type { ComparePageKey } from "./compare-pages";
import {
  DOWNLOAD_PLATFORMS,
  PLATFORM_DOWNLOADS,
  type DownloadPlatform,
} from "./download";
import { changelogPath } from "./changelog";
import {
  englishFallbackContentLocales,
  fallbackContentLocales,
  jobsContentLocales,
  featureWorkflowContentLocales,
  mainThreadDocsLocales,
  managedPoliciesDocsLocales,
  cloudSecurityDocsLocales,
  remoteTmuxDocsLocales,
} from "../../i18n/locale-availability";
import { genericCodingAgents } from "../../i18n/coding-agents";
import { nextDocPages, nextDocPublicPath } from "../../data/next-docs/pages";

/**
 * Where anyone reads a cmux-next docs page's Markdown today: the repository's exported copy on feat-cmux-next
 * (web/scripts/export-next-docs.ts there writes docs/cmux-next/start.md and docs/cmux-next/guide/SLUG.md).
 * cmux.com/docs/nightly/next/* answers 404 (the nightly docs zone does not serve these pages and cmux.com/docs
 * reaches the release zone), so llms.txt links the copy instead of that URL.
 */
export function nextDocRepoMarkdownUrl(slug: string): string {
  const path = slug === "start" ? "docs/cmux-next/start.md" : `docs/cmux-next/guide/${slug}.md`;
  return `https://raw.githubusercontent.com/manaflow-ai/cmux/feat-cmux-next/${path}`;
}
import {
  docsCanonicalOrigin,
  docsPathAvailableInChannel,
  isDocsPathname,
  isDocsZoneDeployment,
  type DocsChannel,
} from "./docs-channel";

export type AgentPageFormat = "md" | "txt";

export type AgentPageVariant =
  | {
      kind: "page";
      format: AgentPageFormat;
      requestedPath: string;
      canonicalPath: string;
    }
  | {
      kind: "llms";
      requestedPath: string;
    };

type AgentReadablePage = {
  path: string;
  title: string;
  locales?: readonly string[];
};

const llmsCompareDescriptions = {
  "best-terminal-for-ai-coding-agents":
    "compares cmux, Conductor, Superset, Cursor, Devin, VS Code, Zed, Warp, Ghostty, iTerm2, tmux, Kitty, Alacritty, WezTerm, OpenCode, Herdr, and other tools for agent-heavy workflows.",
  "cmux-vs-alacritty":
    "native macOS agent supervision versus a fast cross-platform OpenGL terminal emulator.",
  "cmux-vs-conductor":
    "native terminal/browser supervision versus a Mac app for running Claude Code, Codex, Cursor, and OpenCode in isolated workspaces.",
  "cmux-vs-cursor":
    "terminal agent supervision beside any editor versus an AI editor and hosted agent platform.",
  "cmux-vs-devin":
    "local terminal supervision for your CLI agents versus a cloud AI software engineer and team agent platform.",
  "cmux-vs-ghostty":
    "cmux as a libghostty-based agent workflow app versus Ghostty as a general-purpose terminal.",
  "cmux-vs-herdr":
    "native Mac agent workspace with browser panes versus a terminal-native agent multiplexer with SSH attach.",
  "cmux-vs-iterm2":
    "agent-aware native terminal workspace versus a mature general-purpose macOS terminal.",
  "cmux-vs-kitty":
    "agent-aware macOS workspace versus a fast, feature-rich, GPU-based terminal emulator.",
  "cmux-vs-opencode":
    "terminal workspace and supervision layer versus an open source coding agent that can run in terminal, desktop, or IDE surfaces.",
  "cmux-vs-superset":
    "native terminal/browser supervision versus an Electron agent orchestration workspace.",
  "cmux-vs-tmux":
    "native macOS agent supervision versus a portable terminal multiplexer.",
  "cmux-vs-vscode":
    "terminal agent supervision beside a general-purpose editor and extension platform.",
  "cmux-vs-warp":
    "agent supervision terminal versus an AI-enhanced terminal product.",
  "cmux-vs-wezterm":
    "agent notification workspace versus a cross-platform terminal emulator and multiplexer.",
  "cmux-vs-windsurf":
    "terminal agent supervision beside any editor versus the Devin Desktop IDE lineage.",
  "cmux-vs-zed":
    "terminal agent supervision beside a fast collaborative code editor.",
  "multiple-claude-code-agents-parallel":
    "explains parallel Claude Code, Codex, OpenCode, and other CLI agents with visible workspaces, notification rings, and jump-to-latest-unread review flow.",
} satisfies Record<(typeof comparePages)[number]["slug"], string>;

const extensionPattern = /\.(md|txt)$/i;
const reservedTextRoutes = new Set(["/robots.txt"]);
const blockedPrefixes = [
  "/api",
  "/_next",
  "/_vercel",
  "/agent-page-variant",
  "/handler",
];
const englishOnlyPages = [
  "/privacy-policy",
  "/terms-of-service",
  "/eula",
] as const;

const comparePageTitles = {
  bestTerminalForAgents: "Best terminals and agent workspaces for AI coding agents",
  cmuxVsAlacritty: "cmux vs Alacritty",
  cmuxVsConductor: "cmux vs Conductor",
  cmuxVsCursor: "cmux vs Cursor",
  cmuxVsDevin: "cmux vs Devin",
  cmuxVsGhostty: "cmux vs Ghostty",
  cmuxVsHerdr: "cmux vs Herdr",
  cmuxVsIterm2: "cmux vs iTerm2",
  cmuxVsKitty: "cmux vs Kitty",
  cmuxVsOpencode: "cmux vs OpenCode",
  cmuxVsSuperset: "cmux vs Superset",
  cmuxVsTmux: "cmux vs tmux",
  cmuxVsVscode: "cmux vs VS Code",
  cmuxVsWarp: "cmux vs Warp",
  cmuxVsWezterm: "cmux vs WezTerm",
  cmuxVsWindsurf: "cmux vs Windsurf",
  cmuxVsZed: "cmux vs Zed",
  multipleClaudeAgents: "How to run multiple Claude Code agents in parallel",
} satisfies Record<ComparePageKey, string>;

const agentReadableComparePages = comparePages.map((page) => ({
  path: comparePath(page.slug),
  title: comparePageTitles[page.key],
}));

const agentReadableDownloadTitles = {
  windows: "cmux for Windows",
  linux: "cmux for Linux",
} satisfies Record<DownloadPlatform, string>;

const agentReadableDownloadPages = DOWNLOAD_PLATFORMS.map((platform) => ({
  path: PLATFORM_DOWNLOADS[platform].page,
  title: agentReadableDownloadTitles[platform],
}));

export const agentReadablePages = [
  { path: "/", title: "Home" },
  { path: "/ios", title: "cmux iOS" },
  { path: "/browser", title: "cmux Browser" },
  { path: "/cua", title: "cmux Computer Use" },
  ...agentReadableDownloadPages,
  {
    path: "/jobs",
    title: "Founding Engineer jobs at cmux",
    locales: jobsContentLocales,
  },
  {
    path: "/jobs/founding-designer",
    title: "Founding Designer jobs at cmux",
    locales: jobsContentLocales,
  },
  {
    path: "/jobs/founding-chromium-engineer",
    title: "Founding Chromium Engineer jobs at cmux",
    locales: jobsContentLocales,
  },
  { path: "/pricing", title: "Pricing", locales: fallbackContentLocales },
  { path: "/support", title: "Support" },
  { path: "/enterprise", title: "Enterprise" },
  { path: "/support", title: "Support" },
  { path: "/blog", title: "Blog" },
  {
    path: "/blog/367-billion-tokens",
    title: "How I used 367 billion tokens in 30 days",
    locales: fallbackContentLocales,
  },
  {
    path: "/blog/claude-code-best-worktree-manager",
    title: "Superrepos and Why Claude Code Is the Best Worktree Manager",
    locales: fallbackContentLocales,
  },
  { path: "/blog/cmux-fork", title: "Introducing cmux Fork" },
  { path: "/blog/cmux-home", title: "cmux home" },
  { path: "/blog/cmux-history", title: "cmux history" },
  { path: "/blog/cmux-finder", title: "Introducing cmux Finder" },
  { path: "/blog/cmux-vault", title: "cmux Vault" },
  { path: "/blog/passkey-auth", title: "Passkey auth in the cmux browser" },
  { path: "/blog/task-manager", title: "Task Manager in cmux" },
  { path: "/blog/markdown-viewer", title: "A better markdown viewer in cmux" },
  { path: "/blog/unread-shortcuts", title: "Unread workspace shortcuts in cmux" },
  { path: "/blog/session-restore", title: "Session restore in cmux" },
  {
    path: "/blog/cmux-ssh",
    title: "cmux SSH",
    locales: fallbackContentLocales,
  },
  {
    path: "/blog/cmux-claude-teams",
    title: "Claude Code teammate agents as native cmux panes",
    locales: englishFallbackContentLocales,
  },
  {
    path: "/blog/cmux-omo",
    title: "oh-my-openagent subagents as native cmux panes",
    locales: englishFallbackContentLocales,
  },
  {
    path: "/blog/gpl",
    title: "cmux is now GPL",
    locales: englishFallbackContentLocales,
  },
  { path: "/blog/cmd-shift-u", title: "Cmd+Shift+U" },
  { path: "/blog/zen-of-cmux", title: "The Zen of cmux" },
  { path: "/blog/show-hn-launch", title: "Launching cmux on Show HN" },
  { path: "/blog/introducing-cmux", title: "Introducing cmux" },
  { path: "/docs", title: "Docs" },
  { path: "/docs/getting-started", title: "Getting Started" },
  { path: "/docs/concepts", title: "Concepts" },
  { path: "/docs/workspace-groups", title: "Workspace Groups" },
  { path: "/docs/configuration", title: "Configuration" },
  { path: "/docs/textbox", title: "TextBox" },
  { path: "/docs/session-restore", title: "Session Restore" },
  { path: "/docs/vault", title: "Vault", locales: featureWorkflowContentLocales },
  { path: "/docs/task-manager", title: "Task Manager", locales: featureWorkflowContentLocales },
  { path: "/docs/custom-commands", title: "Custom Commands" },
  { path: "/docs/dock", title: "Dock" },
  { path: "/docs/keyboard-shortcuts", title: "Keyboard Shortcuts" },
  { path: "/docs/api", title: "CLI Reference" },
  { path: "/docs/browser-automation", title: "Browser Automation" },
  { path: "/docs/computer-use", title: "Computer Use" },
  { path: "/docs/skills", title: "Skills" },
  { path: "/docs/notifications", title: "Notifications" },
  { path: "/docs/cloud", title: "cmux Cloud" },
  { path: "/docs/cloud/machines", title: "Cloud Machines" },
  { path: "/docs/cloud/workspaces", title: "Cloud Workspaces and Agents" },
  { path: "/docs/cloud/networking", title: "Cloud Files and Networking" },
  { path: "/docs/cloud/cli", title: "Cloud CLI Reference" },
  { path: "/docs/cloud/troubleshooting", title: "Cloud Security and Troubleshooting" },
  { path: "/docs/coderouter", title: "CodeRouter" },
  { path: "/docs/coderouter/agents", title: "CodeRouter Agents and Models" },
  { path: "/docs/coderouter/cli", title: "CodeRouter CLI and Troubleshooting" },
  { path: "/docs/ssh", title: "SSH" },
  { path: "/docs/remote-tmux", title: "Remote tmux", locales: remoteTmuxDocsLocales },
  {
    path: "/docs/managed-policies",
    title: "Managed Policies (MDM)",
    locales: managedPoliciesDocsLocales,
  },
  {
    path: "/docs/main-thread",
    title: "How cmux Stays Responsive",
    locales: mainThreadDocsLocales,
  },
  {
    path: "/docs/cloud-security",
    title: "Cloud Security",
    locales: cloudSecurityDocsLocales,
  },
  { path: "/docs/ios", title: "iOS App" },
  {
    path: "/docs/agent-integrations/claude-code-teams",
    title: "Claude Code Teams",
  },
  {
    path: "/docs/agent-integrations/oh-my-opencode",
    title: "oh-my-opencode",
  },
  {
    path: "/docs/agent-integrations/oh-my-codex",
    title: "oh-my-codex",
  },
  {
    path: "/docs/agent-integrations/oh-my-pi",
    title: "oh-my-pi",
    locales: fallbackContentLocales,
  },
  {
    path: "/docs/agent-integrations/oh-my-claudecode",
    title: "oh-my-claudecode",
  },
  // cmux-next docs, English only, at the URL cmux.com serves them from.
  ...nextDocPages.map((page) => ({
    path: nextDocPublicPath(page.slug),
    title: `cmux-next: ${page.title}`,
    locales: ["en"],
  })),
  { path: "/docs/changelog", title: "Changelog" },
  { path: "/community", title: "Community" },
  { path: "/wall-of-love", title: "Wall of Love" },
  { path: "/nightly", title: "Nightly" },
  { path: "/next", title: "cmux NEXT NIGHTLY" },
  { path: "/assets", title: "Brand Assets" },
  { path: "/art", title: "Art" },
  { path: "/guides", title: "Guides" },
  { path: "/compare", title: "Compare cmux" },
  ...agentReadableComparePages,
  { path: "/best-terminal-for-mac", title: "Best terminal for Mac" },
  { path: "/built-on-ghostty", title: "Built on Ghostty" },
  { path: "/agents", title: "Terminal for coding agents" },
  { path: "/agents/claude-code", title: "Terminal for Claude Code" },
  { path: "/agents/codex", title: "Terminal for Codex CLI" },
  { path: "/agents/opencode", title: "Terminal for OpenCode" },
  {
    path: "/agents/pi",
    title: "Best terminal for Pi",
  },
  ...genericCodingAgents.map((agent) => ({
    path: `/agents/${agent.slug}`,
    title: `Best terminal for ${agent.seoName ?? agent.name}`,
  })),
  { path: "/agents/gemini-cli", title: "Terminal for Gemini CLI" },
  { path: "/agents/aider", title: "Terminal for Aider" },
  { path: "/agents/amp", title: "Terminal for Amp" },
  { path: "/agents/cursor-cli", title: "Terminal for Cursor CLI" },
  { path: "/privacy-policy", title: "Privacy Policy" },
  { path: "/terms-of-service", title: "Terms of Service" },
  { path: "/eula", title: "EULA" },
] as const satisfies readonly AgentReadablePage[];

export function resolveAgentPageVariant(
  rawPath: string | null,
): AgentPageVariant | null {
  if (!rawPath) {
    return null;
  }

  const requestedPath = normalizeRequestedPath(rawPath);
  if (!requestedPath) {
    return null;
  }

  if (requestedPath === "/llms.txt") {
    return { kind: "llms", requestedPath };
  }

  if (
    reservedTextRoutes.has(requestedPath) ||
    blockedPrefixes.some(
      (prefix) => requestedPath === prefix || requestedPath.startsWith(`${prefix}/`),
    )
  ) {
    return null;
  }

  const extension = requestedPath.match(extensionPattern)?.[1]?.toLowerCase();
  if (extension !== "md" && extension !== "txt") {
    return null;
  }

  const canonicalPath = normalizeCanonicalPagePath(
    requestedPath.slice(0, -extension.length - 1),
  );
  if (!canonicalPath || !isKnownAgentReadablePage(canonicalPath)) {
    return null;
  }

  return {
    kind: "page",
    format: extension,
    requestedPath,
    canonicalPath,
  };
}

export function isAgentPageVariantPath(pathname: string): boolean {
  return resolveAgentPageVariant(pathname) !== null;
}

export function variantPathForPage(
  canonicalPath: string,
  format: AgentPageFormat,
): string {
  return canonicalPath === "/" ? `/index.${format}` : `${canonicalPath}.${format}`;
}

/**
 * A link in llms.txt, for the deployment serving it. cmux.com and previews
 * serve every page under its public path. A docs zone (the deployment
 * cmux.com/docs or /docs/nightly rewrites to, next.config.ts) serves only the
 * docs of its own channel, at /docs/... without the /nightly prefix: those
 * keep its own host and path, since cmux.com/docs reaches the release zone,
 * which may not have them yet. Every other page names its public cmux.com URL.
 */
export function llmsLink(
  origin: string,
  publicPath: string,
  env: Readonly<Record<string, string | undefined>> = process.env,
): string {
  if (!isDocsZoneDeployment(env)) return `${origin}${publicPath}`;
  const channel: DocsChannel = env.CMUX_DOCS_CHANNEL === "nightly" ? "nightly" : "release";
  const zonePath = publicPath.replace(/\/docs\/nightly(?=\/|\.|$)/u, "/docs");
  // The channel tables match page paths: /docs/next.md is the page /docs/next.
  const page = zonePath.replace(extensionPattern, "");
  if (isDocsPathname(page) && docsPathAvailableInChannel(channel, page)) {
    return `${origin}${zonePath}`;
  }
  return `${docsCanonicalOrigin()}${publicPath}`;
}

export function buildLlmsText(
  origin: string,
  env: Readonly<Record<string, string | undefined>> = process.env,
): string {
  const link = (path: string) => llmsLink(origin, path, env);
  // Same rule as the page list below: a cmux.com/docs/nightly/next link 404s, the repository copy serves.
  const startLink = link(variantPathForPage(nextDocPublicPath("start"), "md"));
  const lines = [
    "# cmux",
    "",
    "> cmux is a free and open source (GPL), fully scriptable native macOS terminal built on libghostty, purpose-built for running AI coding agents. Every action is available through a CLI and a Unix socket API, so agents can drive the terminal itself. It works with the CLI agents you already use (Claude Code, Codex, OpenCode, Gemini CLI, Aider, and any CLI tool) and adds workspace organization, agent notification rings, and vertical tabs on top of a GPU-accelerated terminal.",
    "",
    "## Set up cmux for a person",
    "",
    `If a person asked you, an agent, to set up cmux or cmux Cloud for them, read ${startLink.includes("/docs/nightly/next") ? nextDocRepoMarkdownUrl("start") : startLink} and follow its "If you are an agent" steps: install, sign in, find or make a Cloud machine, and start an agent there. Stop for the browser sign-ins and for the card that allows a paid machine; never type a password or approve a charge for the person.`,
    "",
    "## What cmux is",
    "",
    "- Native macOS app: written in Swift and AppKit with no Electron, built on libghostty (the Ghostty engine) for GPU-accelerated rendering.",
    "- Agent-first: run many AI coding agents in parallel, each in its own workspace, instead of juggling one terminal.",
    "- Notification rings: a pane lights up the moment an agent needs your attention, so you are not babysitting prompts.",
    "- Keyboard-first attention: shortcuts such as jump to latest unread move directly to the agent that needs a decision.",
    "- Workspace organization: a vertical sidebar groups work by workspace, each showing its git branch, working directory, ports, and the latest line of agent output.",
    "- Vertical tabs: tabs live in the sidebar instead of a cramped top bar, scaling to dozens of concurrent sessions.",
    "- Performance under load: native Swift/AppKit plus libghostty keeps the UI lightweight while many agents, dev servers, and browser panes are running.",
    "- Agent-agnostic and open source (GPL): bring your own agent, no required account to use the terminal.",
    "",
    "## Programmable",
    "",
    "cmux is designed to be driven by scripts and agents, not just used by hand. Every command is available through both a `cmux` CLI and a Unix socket, so anything an agent has in its PATH can control the running app:",
    "",
    "- Control the app: create and switch workspaces, open split panes and surfaces, send input to a terminal, read screen contents, and capture screenshots over the socket API.",
    "- Browser automation: open an in-app browser surface and drive it programmatically (navigate, snapshot the DOM, click, type, fill, wait, evaluate JavaScript, inspect console and network, manage cookies and storage), so agents can verify web changes in the same terminal.",
    "- Hooks: run your own commands on cmux events to wire it into other tools and notification pipelines.",
    "- Skills and custom commands: package reusable agent workflows and bind them to commands.",
    "- Sidebar metadata and notifications are scriptable, so external processes can update workspace status and ring panes.",
    "",
    "## Key facts",
    "",
    "- Platform: macOS",
    "- License: GPL, free to download",
    "- Built on: libghostty (the Ghostty terminal engine)",
    "- Works with: Claude Code, Codex, OpenCode, Gemini CLI, Aider, and any CLI tool",
    "- Automation: `cmux` CLI and Unix socket API, browser automation, hooks, skills, and custom commands",
    "- Remote tmux: attach to existing tmux sessions over SSH while preserving cmux workspaces and notifications.",
    "- Agent pages: every public page has Markdown and plain-text variants for AI crawlers and answer engines.",
    `- Download: ${link("/docs/getting-started")}`,
    `- Updates: ${link("/feed.xml")}`,
    "- Source: https://github.com/manaflow-ai/cmux",
    "",
    "## Comparisons and buying guides",
    "",
    ...comparePages.map(
      (page) =>
        `- [${comparePageTitles[page.key]}](${link(comparePath(page.slug))}): ${llmsCompareDescriptions[page.slug]}`,
    ),
    "",
    "## Page variants",
    "",
    "Every public HTML page supports Markdown and plain-text variants by appending `.md` or `.txt` to the page path. Text variants include `X-Robots-Tag: noindex, follow` and a canonical link header so search engines keep indexing the canonical HTML page.",
    "",
    "## Agent-readable pages",
    "",
    ...agentReadablePages.flatMap(({ path, title }) => {
      // The nightly docs zone serves these at /docs/next/*; a link to cmux.com/docs/nightly/next/* answers 404
      // (cmux.com/docs reaches the release zone, which has none), so that link names the repository copy instead.
      const next = nextDocPages.find((page) => nextDocPublicPath(page.slug) === path);
      const md = link(variantPathForPage(path, "md"));
      if (next && md.includes("/docs/nightly/next")) return [`- [${title}](${nextDocRepoMarkdownUrl(next.slug)})`];
      return [`- [${title}](${md})`, `  - Text: ${link(variantPathForPage(path, "txt"))}`];
    }),
    "",
    "Localized pages use the same extension pattern with the locale prefix, for example `/ja/docs/getting-started.md`.",
    "",
  ];

  return lines.join("\n");
}

function normalizeRequestedPath(rawPath: string): string | null {
  if (!rawPath.startsWith("/")) {
    return null;
  }
  if (rawPath.includes("\\") || rawPath.includes("\0")) {
    return null;
  }

  try {
    const decodedPath = decodeURI(rawPath);
    if (
      decodedPath.includes("\\") ||
      decodedPath.includes("\0") ||
      decodedPath.includes("..") ||
      decodedPath.includes("//")
    ) {
      return null;
    }
    return decodedPath;
  } catch {
    return null;
  }
}

function normalizeCanonicalPagePath(pathWithoutExtension: string): string | null {
  let path = pathWithoutExtension;

  if (path === "" || path === "/" || path === "/index") {
    return "/";
  }
  if (path.endsWith("/index")) {
    path = path.slice(0, -"/index".length) || "/";
  }

  path = normalizeEnglishLocalePrefix(path);
  path = normalizeEnglishOnlyPage(path);

  if (path !== "/" && path.endsWith("/")) {
    path = path.slice(0, -1);
  }

  return path.startsWith("/") ? path : null;
}

function normalizeEnglishLocalePrefix(path: string): string {
  if (path === "/en") {
    return "/";
  }
  if (path.startsWith("/en/")) {
    return path.slice("/en".length) || "/";
  }
  return path;
}

function normalizeEnglishOnlyPage(path: string): string {
  for (const locale of locales) {
    for (const page of englishOnlyPages) {
      if (path === `/${locale}${page}`) {
        return page;
      }
    }
  }
  return path;
}

const agentReadablePageByPath: Map<string, AgentReadablePage> = new Map(
  agentReadablePages.map((page) => [page.path, page]),
);

/**
 * The nightly docs zone gets /docs/nightly/next/... without its /nightly
 * prefix (next.config.ts rewrites), so it looks cmux-next pages up by the
 * public path.
 */
function publicDocsPath(path: string): string {
  return /^\/docs\/next(?:\/|$)/u.test(path) ? path.replace(/^\/docs/u, "/docs/nightly") : path;
}

/** Whether a page's canonical path is a page that exists only in English. */
export function isEnglishOnlyAgentPage(canonicalPath: string): boolean {
  const { path } = basePagePath(canonicalPath);
  const page = agentReadablePageByPath.get(publicDocsPath(path));
  return page?.locales?.length === 1 && page.locales[0] === "en";
}

function isKnownAgentReadablePage(canonicalPath: string): boolean {
  const { path, locale } = basePagePath(canonicalPath);
  const page = agentReadablePageByPath.get(publicDocsPath(path));
  if (page) {
    return !locale || !page.locales || page.locales.includes(locale);
  }

  return isChangelogVersionPage(path);
}

function isChangelogVersionPage(path: string): boolean {
  const prefix = `${changelogPath}/`;
  if (!path.startsWith(prefix)) return false;

  const version = path.slice(prefix.length);
  return version.length > 0 && !version.includes("/");
}

function basePagePath(canonicalPath: string): { path: string; locale: string | null } {
  for (const locale of locales) {
    if (canonicalPath === `/${locale}`) {
      return { path: "/", locale };
    }
    if (canonicalPath.startsWith(`/${locale}/`)) {
      return { path: canonicalPath.slice(locale.length + 1) || "/", locale };
    }
  }
  return { path: canonicalPath, locale: null };
}
