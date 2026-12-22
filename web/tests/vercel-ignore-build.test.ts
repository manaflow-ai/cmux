import { expect } from "bun:test";
import { concurrentTest as test } from "./helpers/concurrent-test";
import { runChild, runChildOk } from "./helpers/run-child";
import {
  copyFileSync,
  existsSync,
  mkdtempSync,
  mkdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const ignoreBuildScript = fileURLToPath(
  new URL("../tools/vercel-ignore-build.sh", import.meta.url),
);

interface RepositoryFixture {
  repository: string;
  git: (...args: string[]) => Promise<string>;
  commit: (message: string) => Promise<string>;
  ignoreBuild: (
    previous: string | undefined,
    current: string,
    root?: string,
  ) => Promise<number | null>;
  trackTempDir: (dir: string) => void;
}

/** Creates an isolated Git repository fixture and removes it (plus any tracked clones) on exit. */
async function withRepository<T>(
  run: (fixture: RepositoryFixture) => Promise<T>,
): Promise<T> {
  const repository = mkdtempSync(join(tmpdir(), "cmux-vercel-ignore-"));
  const extraDirs: string[] = [];

  const git = async (...args: string[]): Promise<string> => {
    const result = await runChildOk("git", args, {
      cwd: repository,
    });
    return result.stdout.trim();
  };

  const commit = async (message: string): Promise<string> => {
    await git("add", ".");
    await git(
      "-c",
      "user.name=Vercel test",
      "-c",
      "user.email=test@example.com",
      "commit",
      "-m",
      message,
    );
    return await git("rev-parse", "HEAD");
  };

  const ignoreBuild = async (
    previous: string | undefined,
    current: string,
    root: string = repository,
  ): Promise<number | null> => {
    const result = await runChild("bash", [ignoreBuildScript], {
      cwd: join(root, "web"),
      env: {
        ...process.env,
        VERCEL_GIT_PREVIOUS_SHA: previous ?? "",
        VERCEL_GIT_COMMIT_SHA: current,
      },
    });
    return result.status;
  };

  try {
    mkdirSync(join(repository, "web", "app"), { recursive: true });
    mkdirSync(join(repository, "web", "tools"), { recursive: true });
    mkdirSync(join(repository, "config", "iroh"), { recursive: true });
    mkdirSync(join(repository, "workers", "presence", "src", "generated"), {
      recursive: true,
    });
    mkdirSync(join(repository, "Sources"), { recursive: true });
    writeFileSync(
      join(repository, "web", "app", "page.tsx"),
      "export default null;\n",
    );
    writeFileSync(join(repository, ".vercelignore"), "node_modules/\n");
    writeFileSync(join(repository, "CHANGELOG.md"), "## [1.0.0] - 2026-01-01\n");
    writeFileSync(
      join(repository, "config", "iroh", "managed-relay-catalog.json"),
      "{}\n",
    );
    writeFileSync(
      join(repository, "workers", "presence", "src", "generated", "managedRelayCatalog.ts"),
      "export {};\n",
    );
    writeFileSync(join(repository, "Sources", "App.swift"), "let app = true\n");
    await git("init", "-q");
    await git("config", "user.name", "Vercel test");
    await git("config", "user.email", "test@example.com");

    return await run({
      repository,
      git,
      commit,
      ignoreBuild,
      trackTempDir: (dir: string) => {
        extraDirs.push(dir);
      },
    });
  } finally {
    if (existsSync(repository)) {
      rmSync(repository, { recursive: true, force: true });
    }
    // Also on a failing assertion: a leaked shallow clone is ~130 MB, and a few
    // reruns of a red test would fill a runner's tmpfs.
    for (const dir of extraDirs) {
      if (existsSync(dir)) {
        rmSync(dir, { recursive: true, force: true });
      }
    }
  }
}

test("skips commits that do not change web build inputs", async () => {
  await withRepository(async ({ repository, commit, ignoreBuild }) => {
    const base = await commit("base");

    expect(await ignoreBuild(undefined, base)).toBe(1);
    expect(await ignoreBuild(base, base)).toBe(0);

    writeFileSync(join(repository, "Sources", "App.swift"), "let app = false\n");
    const nativeChange = await commit("native change");
    expect(await ignoreBuild(base, nativeChange)).toBe(0);
  });
});

test("builds when a web or shared build input changes", async () => {
  await withRepository(async ({ repository, commit, ignoreBuild }) => {
    const base = await commit("base");

    writeFileSync(
      join(repository, "web", "app", "page.tsx"),
      "export default function Page() {}\n",
    );
    const webChange = await commit("web change");
    expect(await ignoreBuild(base, webChange)).toBe(1);

    rmSync(join(repository, "web", "app", "page.tsx"));
    const webDeletion = await commit("web deletion");
    expect(await ignoreBuild(webChange, webDeletion)).toBe(1);

    writeFileSync(join(repository, "CHANGELOG.md"), "## [1.0.1] - 2026-01-02\n");
    const changelogChange = await commit("changelog change");
    expect(await ignoreBuild(webDeletion, changelogChange)).toBe(1);

    writeFileSync(join(repository, ".vercelignore"), "node_modules/\nbuild/\n");
    const vercelIgnoreChange = await commit("Vercel ignore change");
    expect(await ignoreBuild(changelogChange, vercelIgnoreChange)).toBe(1);

    writeFileSync(
      join(repository, "config", "iroh", "managed-relay-catalog.json"),
      '{"sequence":2}\n',
    );
    const configChange = await commit("relay config change");
    expect(await ignoreBuild(vercelIgnoreChange, configChange)).toBe(1);

    writeFileSync(
      join(
        repository,
        "workers",
        "presence",
        "src",
        "generated",
        "managedRelayCatalog.ts",
      ),
      "export const sequence = 2;\n",
    );
    const generatedChange = await commit("generated relay change");
    expect(await ignoreBuild(configChange, generatedChange)).toBe(1);
    expect(await ignoreBuild("missing-sha", generatedChange)).toBe(1);
  });
}, 15000);

test("skips changes that cannot affect the deployed web output", async () => {
  await withRepository(async ({ repository, commit, ignoreBuild }) => {
    const base = await commit("base");

    mkdirSync(join(repository, "web", "tests"), { recursive: true });
    writeFileSync(join(repository, "web", "tests", "example.test.ts"), "test();\n");
    const testChange = await commit("test change");
    expect(await ignoreBuild(base, testChange)).toBe(0);

    writeFileSync(join(repository, "web", "tools", "build-docs-search.mjs"), "console.log('changed');\n");
    const buildToolChange = await commit("build tool change");
    expect(await ignoreBuild(testChange, buildToolChange)).toBe(1);
  });
});

test("builds for new production directories and docs deployment configuration", async () => {
  await withRepository(async ({ repository, commit, ignoreBuild }) => {
    let previous = await commit("base");
    for (const file of ["lib/new-runtime.ts", "vercel.docs-channel.json", "pagefind.yml"]) {
      const destination = join(repository, "web", file);
      mkdirSync(join(destination, ".."), { recursive: true });
      writeFileSync(destination, "changed\n");
      const current = await commit(`add ${file}`);
      expect(await ignoreBuild(previous, current)).toBe(1);
      previous = current;
    }
  });
});

test("skips local scripts but builds when a commit also changes production files", async () => {
  await withRepository(async ({ repository, commit, ignoreBuild }) => {
    const base = await commit("base");
    mkdirSync(join(repository, "web", "scripts"), { recursive: true });
    writeFileSync(join(repository, "web", "scripts", "dev-local.sh"), "echo local\n");
    const localChange = await commit("local script change");
    expect(await ignoreBuild(base, localChange)).toBe(0);

    writeFileSync(join(repository, "web", "app", "page.tsx"), "export default 1;\n");
    const mixedChange = await commit("production change");
    expect(await ignoreBuild(base, mixedChange)).toBe(1);
    expect(await ignoreBuild(mixedChange, "missing-current-sha")).toBe(1);
  });
});

test("recovers the previous deployment from outside a shallow clone", async () => {
  await withRepository(async ({ repository, git, commit, ignoreBuild, trackTempDir }) => {
    // Vercel clones shallowly. main lands commits faster than that clone is
    // deep, so the previously deployed commit is normally missing from it.
    const deployed = await commit("deployed");
    for (let index = 0; index < 5; index += 1) {
      writeFileSync(join(repository, "Sources", "App.swift"), `let app = ${index}\n`);
      await commit(`native change ${index}`);
    }
    const head = await git("rev-parse", "HEAD");

    const shallow = mkdtempSync(join(tmpdir(), "cmux-vercel-shallow-"));
    trackTempDir(shallow);
    rmSync(shallow, { recursive: true, force: true });
    await runChildOk("git", [
      "clone", "--depth", "1", "--branch", await git("rev-parse", "--abbrev-ref", "HEAD"),
      `file://${repository}`, shallow,
    ]);
    const deployedLookup = await runChild("git", ["cat-file", "-e", `${deployed}^{commit}`], { cwd: shallow });
    expect(deployedLookup.signal).toBeNull();
    expect(deployedLookup.status).not.toBe(0);

    // Nothing under web/ changed, so the build must be skipped even though the
    // marker is outside the clone. Before the fetch, this returned 1.
    expect(await ignoreBuild(deployed, head, shallow)).toBe(0);
  });
}, 30000);

test("still builds when the previous deployment cannot be fetched at all", async () => {
  await withRepository(async ({ repository, git, commit, ignoreBuild, trackTempDir }) => {
    const base = await commit("base");
    const shallow = mkdtempSync(join(tmpdir(), "cmux-vercel-unreachable-"));
    trackTempDir(shallow);
    rmSync(shallow, { recursive: true, force: true });
    await runChildOk("git", [
      "clone", "--depth", "1", "--branch", await git("rev-parse", "--abbrev-ref", "HEAD"),
      `file://${repository}`, shallow,
    ]);

    // A commit no remote has: the fetch fails and the build still runs.
    expect(await ignoreBuild("0".repeat(40), base, shallow)).toBe(1);
    expect(await ignoreBuild(undefined, base, shallow)).toBe(1);
  });
}, 30000);

test("the deployment exclusions keep the history this script reads", async () => {
  await withRepository(async ({ repository, commit, ignoreBuild }) => {
    // Every decision here comes from Git. If .vercelignore excludes .git, and
    // Vercel applies it before the ignored-build command, nothing can be
    // compared and every push builds. Assert with the repository's real rules.
    // Copy before the baseline: .vercelignore is itself a build input, so
    // changing it inside the compared range would correctly force a build.
    copyFileSync(
      fileURLToPath(new URL("../../.vercelignore", import.meta.url)),
      join(repository, ".vercelignore"),
    );
    const base = await commit("base");
    const excluded = await runChild(
      "git",
      ["-c", "core.excludesFile=.vercelignore", "check-ignore", "--no-index", ".git/HEAD"],
      { cwd: repository },
    );
    expect(excluded.signal).toBeNull();
    expect(excluded.status).not.toBe(0);

    writeFileSync(join(repository, "Sources", "App.swift"), "let app = false\n");
    expect(await ignoreBuild(base, await commit("native change"))).toBe(0);
  });
});
