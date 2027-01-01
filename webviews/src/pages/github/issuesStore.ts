// The GitHub page's issues view: a repository's issues (`#/issues?repo=<owner/name>`) and one issue
// with its comments (`#/issue?url=<address>`). The host reads each through the GitHub host op
// (`cmux.github.issues.list`, `cmux.github.issue.details`, GitHubPageProvider.swift); the page asks
// once per route, again when the person comes back to the tab, and again every REFRESH_MS while shown.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { PageClient } from "../shared/pageClient";
import { userMessage } from "../shared/userMessage";
import { REFRESH_MS } from "./store";
import {
  GitHubOps,
  issueRoute,
  issuesRoute,
  routedIssue,
  routedIssues,
  type GitHubIssue,
  type GitHubIssueComment,
} from "./types";

export type IssuesView = { kind: "list"; repo: string } | { kind: "issue"; repo: string; number: number; url: string };

export interface IssuesSnapshot {
  /** What the route names; undefined when it names no issue view (the pull request page draws). */
  view?: IssuesView;
  /** The list, once the host answered. */
  issues?: GitHubIssue[];
  /** The issue and its comments, once the host answered. */
  issue?: GitHubIssue;
  comments?: GitHubIssueComment[];
  /** An ask is in flight and nothing is drawn yet. */
  loading: boolean;
  /** Why the last read failed, in the host's words. */
  failure?: string;
}

const NOOP = () => {};
const SWALLOW = () => undefined;
const DEFAULT_NAVIGATE = (hash: string) => {
  location.hash = hash;
};
const DEFAULT_VISIBLE = () => typeof document === "undefined" || !isPageHidden(document);

export class IssuesStore {
  private snapshot: IssuesSnapshot = { loading: false };
  private listeners = new Set<() => void>();
  private refreshCleanup: (() => void) | undefined;
  /** Bumped by every new view, so an answer for the one before is dropped. */
  private generation = 0;

  constructor(
    private readonly client: PageClient | null,
    /** Moves the page to another route (main.tsx sets `location.hash`; the gallery routes in place). */
    private readonly navigate: (hash: string) => void = DEFAULT_NAVIGATE,
    private readonly visible: () => boolean = DEFAULT_VISIBLE,
  ) {}

  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };

  getSnapshot = () => this.snapshot;

  /** Shows the issue view `hash` routes to; the same one again only asks the host again. */
  route(hash: string): Promise<void> {
    const issue = routedIssue(hash);
    const list = routedIssues(hash);
    const view: IssuesView | undefined = issue
      ? { kind: "issue", ...issue }
      : list
        ? { kind: "list", repo: list.repo }
        : undefined;
    if (key(view) !== key(this.snapshot.view)) {
      this.generation += 1;
      this.clearRefresh();
      this.set({ view, loading: view !== undefined });
    }
    return this.ask();
  }

  /** Asks the host for the routed view now (coming back to the tab, a timer). */
  async ask(): Promise<void> {
    this.clearRefresh();
    const view = this.snapshot.view;
    if (!view || !this.client) return;
    const generation = this.generation;
    try {
      if (view.kind === "list") {
        const reply = await this.client.call<{ issues?: GitHubIssue[] | null }>(GitHubOps.issues, { repo: view.repo });
        if (generation !== this.generation) return;
        const issues = Array.isArray(reply?.issues) ? reply.issues : [];
        this.set({ ...this.snapshot, issues, loading: false, failure: undefined });
      } else {
        const reply = await this.client.call<{ issue?: GitHubIssue | null; comments?: GitHubIssueComment[] | null }>(
          GitHubOps.issue,
          { url: view.url },
        );
        if (generation !== this.generation) return;
        const issue = reply?.issue && typeof reply.issue.number === "number" ? reply.issue : undefined;
        const comments = Array.isArray(reply?.comments) ? reply.comments : [];
        this.set({ ...this.snapshot, issue, comments, loading: false, failure: undefined });
      }
    } catch (error) {
      if (generation !== this.generation) return;
      // What the page had stays; the failure says why it did not refresh.
      this.set({ ...this.snapshot, loading: false, failure: userMessage(error) });
    }
    this.scheduleRefresh(generation);
  }

  private clearRefresh(): void {
    this.refreshCleanup?.();
    this.refreshCleanup = undefined;
  }

  private scheduleRefresh(generation: number): void {
    this.clearRefresh();
    const start = Date.now();
    const dueAt = start + REFRESH_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = NOOP;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      if (this.refreshCleanup === cleanup) this.refreshCleanup = undefined;
      if (generation === this.generation && this.visible()) void this.ask();
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        fire();
        return;
      }
      // timeout: periodic GitHub issues refresh; hibernates while hidden.
      timer = setTimeout(() => {
        timer = undefined;
        fire();
      }, left);
    };
    const cleanup = () => {
      done = true;
      clear();
      unsubscribe();
    };
    this.refreshCleanup = cleanup;
    if (this.visible()) arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else if (this.visible()) arm(Date.now());
      });
    }
  }

  /** Opens `issue` in this page. */
  openIssue(issue: GitHubIssue): void {
    this.navigate(issueRoute(issue.html_url));
  }

  /** Back to the repository's list. */
  openList(repo = this.snapshot.view?.repo): void {
    if (repo) this.navigate(issuesRoute(repo));
  }

  /** Opens the issue's (or the list's) web page in a cmux tab. */
  openOnGitHub(url = webURL(this.snapshot.view)): void {
    if (url && this.client) void this.client.call(GitHubOps.openIn, { url, browserId: "cmux" }).catch(SWALLOW);
  }

  stop(): void {
    this.clearRefresh();
    this.generation += 1;
  }

  private set(next: IssuesSnapshot) {
    this.snapshot = next;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    for (const listener of this.listeners) listener();
  }
}

function key(view: IssuesView | undefined): string {
  return !view ? "" : view.kind === "list" ? `list:${view.repo}` : `issue:${view.url}`;
}

function webURL(view: IssuesView | undefined): string | undefined {
  return !view ? undefined : view.kind === "list" ? `https://github.com/${view.repo}/issues` : view.url;
}
