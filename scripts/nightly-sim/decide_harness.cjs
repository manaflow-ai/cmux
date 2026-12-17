// Run nightly.yml's real decide step (scripts/ci/nightly-steps/decide.cjs) with GitHub stubbed from a world file.
// node decide_harness.cjs REPO_ROOT WORLD_JSON -> prints {"outputs", "annotations", "failed", "calls"} as JSON.
//
// The world names what GitHub would answer: refs (tags/nightly-next -> {type, sha}), tag objects, release bodies,
// commit dates and compare answers. An API call the world does not answer throws a 500 (decide reads that as
// "unknown" and builds, as it does on a real API failure); the call is listed in "calls" either way. exec runs the
// real scripts decide shells out to (nightly-publication-marker.py, nightly_build_inputs.py, live_apply.py).
'use strict';
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');

const [repoRoot, worldPath] = process.argv.slice(2);
const world = JSON.parse(fs.readFileSync(worldPath, 'utf8'));
const outputs = {};
const annotations = [];
const calls = [];
let failed = null;

function httpError(status, message) {
  const error = new Error(message || `HTTP ${status}`);
  error.status = status;
  error.response = { headers: {} };
  return error;
}

function answer(name, key, value) {
  calls.push(`${name} ${key}${value === undefined ? ' (unstubbed: 500)' : ''}`);
  if (value === undefined) throw httpError(500, `nightly-sim: no stub for ${name} ${key}`);
  if (value && value.status) throw httpError(value.status, value.message);
  return { data: value };
}

function octokit() {
  return {
    hook: { wrap() {} },
    request: async () => { throw httpError(500, 'nightly-sim: raw request'); },
    rest: {
      git: {
        getRef: async ({ ref }) => answer('git.getRef', ref, (world.refs || {})[ref] === undefined
          ? { status: 404 } : { object: world.refs[ref] }),
        getTag: async ({ tag_sha }) => answer('git.getTag', tag_sha, (world.tag_objects || {})[tag_sha]),
        getCommit: async ({ commit_sha }) => {
          const date = (world.commit_dates || {})[commit_sha];
          return answer('git.getCommit', commit_sha, date === undefined ? undefined : { committer: { date } });
        },
      },
      repos: {
        getReleaseByTag: async ({ tag }) => answer('repos.getReleaseByTag', tag,
          (world.releases || {})[tag] === undefined ? { status: 404 } : { body: world.releases[tag] }),
        compareCommitsWithBasehead: async ({ basehead }) => answer('repos.compareCommitsWithBasehead', basehead,
          (world.compare || {})[basehead]),
      },
    },
  };
}

const exec = {
  getExecOutput: async (cmd, args, options = {}) => {
    calls.push(`exec ${cmd} ${args.join(' ')}`);
    const run = spawnSync(cmd, args, { cwd: repoRoot, input: options.input, encoding: 'utf8' });
    if (run.status !== 0 && !options.ignoreReturnCode) {
      throw new Error(`${cmd} ${args.join(' ')} exited ${run.status}: ${run.stderr}`);
    }
    return { exitCode: run.status, stdout: run.stdout || '', stderr: run.stderr || '' };
  },
};

const summary = {
  addHeading() { return summary; },
  addTable() { return summary; },
  addRaw() { return summary; },
  write() { return summary; },
};
const core = {
  setOutput: (name, value) => { outputs[name] = String(value); },
  notice: (message) => annotations.push({ level: 'notice', message: String(message) }),
  warning: (message) => annotations.push({ level: 'warning', message: String(message) }),
  error: (message) => annotations.push({ level: 'error', message: String(message) }),
  info: () => {},
  debug: () => {},
  setFailed: (message) => { failed = String(message); annotations.push({ level: 'error', message: String(message) }); },
  summary,
};

for (const [key, value] of Object.entries(world.env || {})) process.env[key] = value;
const context = {
  eventName: world.context.eventName,
  ref: world.context.ref,
  sha: world.context.sha,
  payload: world.context.payload || {},
  repo: { owner: 'manaflow-ai', repo: 'cmux' },
  runId: world.context.runId,
};

(async () => {
  const decide = require(world.decidePath || path.join(repoRoot, 'scripts/ci/nightly-steps/decide.cjs'));
  const github = octokit();
  try {
    await decide({ require, __original_require__: require, github, octokit: github, getOctokit: octokit, context, core,
      exec, glob: {}, io: {} });
  } catch (error) {
    failed = `decide threw: ${error && error.message}`;
  }
  process.stdout.write(JSON.stringify({ outputs, annotations, failed, calls }));
})();
