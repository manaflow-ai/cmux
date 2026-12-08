import { byRecentUse } from "../projectRepos";

export type ProjectOrderStats = Readonly<{
  sorts: number;
  sortedItems: number;
}>;

/// Keeps a New Tab's project slots stable while host answers and chat activity arrive.
/// Existing rows retain their first place. New rows are inserted after them in the current
/// recency order, so the page settles without moving anything already painted.
export class ProjectOrder<T extends { cwd: string }> {
  private opening: unknown = undefined;
  private placed: string[] = [];
  private initialized = false;
  private sorts = 0;
  private sortedItems = 0;

  get stats(): ProjectOrderStats {
    return { sorts: this.sorts, sortedItems: this.sortedItems };
  }

  order(projects: readonly T[], recent: readonly string[], opening: unknown): T[] {
    if (!this.initialized || this.opening !== opening) {
      this.initialized = true;
      this.opening = opening;
      this.placed = this.sortNew(projects, recent);
    } else {
      const seen = new Set(this.placed);
      const added = projects.filter((project) => !seen.has(project.cwd));
      if (added.length) this.placed.push(...this.sortNew(added, recent));
    }

    const current = new Map(projects.map((project) => [project.cwd, project] as const));
    return this.placed.flatMap((cwd) => {
      const project = current.get(cwd);
      return project ? [project] : [];
    });
  }

  private sortNew(projects: readonly T[], recent: readonly string[]): string[] {
    this.sorts += 1;
    this.sortedItems += projects.length;
    return byRecentUse(projects, recent).map((project) => project.cwd);
  }
}
