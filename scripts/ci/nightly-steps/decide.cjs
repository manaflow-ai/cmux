// nightly.yml decide: "Decide whether a nightly build is needed" (actions/github-script).
// Moved out of the workflow to keep nightly.yml under GitHub's workflow file size limit
// (tests/test_ci_workflow_file_size.py); the step's env: still sets every input. The step calls this with the
// same names github-script gives an inline script, and returns its result, so the step's outputs are unchanged.
module.exports = async ({require, __original_require__, github, octokit, getOctokit, context, core, exec, glob, io}) => {
// GitHub API rate limits (the installation's shared hourly budget, or a secondary limit) must not
// fail the nightly: run 41153241702's decide died on "API rate limit exceeded for installation".
// A rate-limited read first goes again on the spare token (another installation's budget), when the
// job minted one. Otherwise every request waits for the limit's reset (Retry-After, else
// x-ratelimit-reset) and tries again. Transient HTTP failures on reads have a separate, short retry budget.
// The core budget resets hourly, so
// one 65-minute window covers the whole decision: every reset and Retry-After wait of every request
// comes out of it (run 44849687076 gave up at a 20-minute cap at 01:42Z; the reset was 01:51Z).
const spareReader = process.env.SPARE_READ_TOKEN ? getOctokit(process.env.SPARE_READ_TOKEN) : null;
// JOB_END_EPOCH (the job's timeout-minutes) caps it too: a wait the job cannot finish fails now, naming
// the reset, instead of the runner cancelling the job mid-sleep with no verdict.
const jobEnd = Number(process.env.JOB_END_EPOCH) * 1000 - 90 * 1000;
const deadline = Math.min(Date.now() + 65 * 60 * 1000, Number.isFinite(jobEnd) && jobEnd > 0 ? jobEnd : Infinity);
if (github.hook && typeof github.hook.wrap === 'function') github.hook.wrap('request', async (request, options) => {
  let transientRetries = 0;
  for (let attempt = 1; ; attempt += 1) {
    try {
      return await request(options);
    } catch (error) {
      const status = error && error.status;
      const headers = (error && error.response && error.response.headers) || {};
      const message = String((error && error.message) || '');
      const limited = (status === 403 || status === 429) &&
        (headers['x-ratelimit-remaining'] === '0' || headers['retry-after'] !== undefined || /rate limit/i.test(message));
      if (!limited) {
        // Octokit reports a connection timeout as status 500, even without a
        // response. Retry only reads: never replay a potentially committed write.
        const method = String(options.method || 'GET').toUpperCase();
        const delay = [1000, 3000][transientRetries];
        if (method !== 'GET' || ![408, 500, 502, 503, 504].includes(status) ||
            delay === undefined || Date.now() + delay >= deadline) throw error;
        transientRetries += 1;
        core.warning(`GitHub API transient error (${status}) on GET ${options.url}; retrying in ${delay / 1000} s (${transientRetries}/2)`);
        await new Promise((resolve) => setTimeout(resolve, delay));
        continue;
      }
      if (spareReader && String(options.method || 'GET').toUpperCase() === 'GET') {
        try {
          const { headers: { authorization, ...spareHeaders } = {}, request: _hooks, ...route } = options;
          const response = await spareReader.request({ ...route, headers: spareHeaders });
          core.notice(`GitHub API rate limited (${status}) on GET ${options.url}; read it with the spare token`);
          return response;
        } catch (spareError) {
          core.warning(`the spare token could not read ${options.url} either (${spareError && spareError.status}); waiting for the reset`);
        }
      }
      if (Date.now() >= deadline) throw error;
      const retryAfter = Number(headers['retry-after']);
      const reset = Number(headers['x-ratelimit-reset']);
      let waitMs = Number.isFinite(retryAfter) && retryAfter > 0 ? retryAfter * 1000
        : Number.isFinite(reset) && reset > 0 ? reset * 1000 - Date.now() + 2000
        : Math.min(60000 * attempt, 300000);
      if (waitMs > deadline - Date.now()) {
        const until = new Date(Date.now() + waitMs).toISOString().slice(11, 16) + 'Z';
        core.error(`rate-limited until ${until}; not waiting ${Math.round(waitMs / 1000)} s: the job ends first (JOB_END_EPOCH). Rerun after ${until}.`, {title: 'GitHub rate limit'});
        throw error;
      }
      waitMs = Math.max(5000, Math.min(waitMs, 3660000, deadline - Date.now()));
      core.warning(`GitHub API rate limited (${status}) on ${options.method} ${options.url}; retrying in ${Math.round(waitMs / 1000)} s (attempt ${attempt})`);
      await new Promise((resolve) => setTimeout(resolve, waitMs));
    }
  }
});
const unsignedResume = Boolean(process.env.UNSIGNED_RUN || process.env.UNSIGNED_ATTEMPT);
if (unsignedResume && (context.eventName !== 'workflow_dispatch' || context.ref !== 'refs/heads/nightly-next' ||
    !/^[1-9][0-9]*$/.test(process.env.UNSIGNED_RUN || '') || !/^[1-9][0-9]?$/.test(process.env.UNSIGNED_ATTEMPT || '') ||
    ['BUILD_ONLY', 'SEED_ONLY', 'FAST_BUILD', 'CONTINUE_ONLY', 'NOTARY_TEST_PASSWORDS', 'NOTARY_TEST_BROWSER_DATA', 'NOTARY_PROBE'].some(key => process.env[key] === 'true') ||
    (process.env.NOTARY_IMPORT_PART || 'none') !== 'none')) {
  core.setFailed('unsigned resume requires an exact run/attempt on nightly-next, with no other build or notary mode');
  return;
}
// A republish builds, signs and notarizes nothing: republish-nightly-next fetches the given run's
// verified build and publish-nightly publishes it as a recovered one, with this run's tooling.
const republish = Boolean(process.env.REPUBLISH_RUN || process.env.REPUBLISH_ATTEMPT);
if (republish && (unsignedResume || context.eventName !== 'workflow_dispatch' || context.ref !== 'refs/heads/nightly-next' ||
    !/^[1-9][0-9]*$/.test(process.env.REPUBLISH_RUN || '') || !/^[1-9][0-9]?$/.test(process.env.REPUBLISH_ATTEMPT || '') ||
    ['BUILD_ONLY', 'SEED_ONLY', 'FAST_BUILD', 'CONTINUE_ONLY', 'NOTARY_TEST_PASSWORDS', 'NOTARY_TEST_BROWSER_DATA', 'NOTARY_PROBE'].some(key => process.env[key] === 'true') ||
    (process.env.NOTARY_IMPORT_PART || 'none') !== 'none')) {
  core.setFailed('republish requires an exact run/attempt on nightly-next, with no other build or notary mode');
  return;
}
core.setOutput('republish_run', republish ? process.env.REPUBLISH_RUN : '');
core.setOutput('republish_attempt', republish ? process.env.REPUBLISH_ATTEMPT : '');
const loopRetry = process.env.LOOP_RETRY || '';
// A loop retry runs at the head when it is dispatched, which can be newer than a saved unsigned
// app's commit, so it always builds again: naming an unsigned run would publish that older app.
if (loopRetry && (context.eventName !== 'workflow_dispatch' || context.ref !== 'refs/heads/nightly-next' ||
    !/^[12]$/.test(loopRetry) || republish || unsignedResume)) {
  core.setFailed('nightly_next_loop_retry is 1 or 2, on nightly-next, and never a republish or an unsigned resume');
  return;
}
// The loop retries its own failed run (retry-nightly-next): an unsigned resume from anywhere else
// (main's feed watch) would only take the nightly mini beside the loop, so it builds nothing.
const resumeOutsideLoop = unsignedResume;
let forceBuild = unsignedResume || republish || process.env.FORCE_BUILD === 'true';
const seedOnly = process.env.SEED_ONLY === 'true';
// A build-only run measures the unsigned universal app build (cold
// or warm cache) and stops there: no helper, signing, notarization,
// dSYM upload, or publication, so it is safe to dispatch from a
// branch. It always builds the production workload, so the fast
// arm64 path is ignored, and it never depends on the nightly tag.
const buildOnly = process.env.BUILD_ONLY === 'true';
const coldCache = buildOnly && process.env.COLD_CACHE === 'true';
const fastBuild = !buildOnly && process.env.FAST_BUILD === 'true';
core.setOutput('fast_build', fastBuild ? 'true' : 'false');
core.setOutput('build_only', buildOnly ? 'true' : 'false');
core.setOutput('cold_cache', coldCache ? 'true' : 'false');
const { owner, repo } = context.repo;
const requestedRef = context.ref.startsWith('refs/heads/')
  ? context.ref.replace('refs/heads/', '')
  : 'main';
// `rc/<version>` branches publish the RC channel. Any other
// non-main ref is a branch dogfood run that publishes nothing.
// `rc-dry/<name>` is the RC build outside rc/** (rc/** is admin-only by ruleset, and only it, main and v* reach the
// release environment): the RC track and variants, never signed, notarized or published. `rc/dry/<name>` stays
// a publish-nothing RC too.
// RC_DRY (nightly.yml's rc_dry dispatch input, 'intel') makes a dispatched run the same RC dry run on any branch:
// rc-intel-dry-run.yml dispatches it on feat-cmux-next, since moving an rc-dry/ ref to the tip is refused without
// the workflows scope (the tip changes .github/workflows), and the App token must not get that scope.
const rcDryInput = context.eventName === 'workflow_dispatch' ? (process.env.RC_DRY || '').trim() : '';
if (rcDryInput && rcDryInput !== 'intel') {
  core.setFailed(`rc_dry is '' or 'intel', not '${rcDryInput}'`);
  return;
}
// Only a version branch, rc/vX.Y.Z (scripts/release/cut-rc.sh refuses any other name), publishes the RC channel. Any
// other rc/<name> (a test lane such as rc/tui-reuse-x86-64-only, merged up from feat-cmux-next) runs as a dry run,
// so a green test push can never replace the RC that testers install from files.cmux.com/rc.
const isRcVersionRef = /^rc\/v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$/.test(requestedRef);
const isRcDryRun = requestedRef.startsWith('rc-dry/') || (requestedRef.startsWith('rc/') && !isRcVersionRef)
  || rcDryInput === 'intel';
if (isRcDryRun && (fastBuild || seedOnly || unsignedResume || republish || loopRetry)) {
  core.setFailed('An RC dry run must compile both architectures; fast, seed-only, resume, republish and loop retry are incompatible.');
  return;
}
const isRcRef = requestedRef.startsWith('rc/') || isRcDryRun; // RC_DRY: an rc dry run by input
core.setOutput('rc_dry_run', isRcDryRun ? 'true' : 'false');
// `nightly-next` publishes the cmux-next track (see the header).
const isMainRef = requestedRef === 'main' && !isRcDryRun;
const isNextRef = requestedRef === 'nightly-next' && !isRcDryRun;
const isTrackRef = isMainRef || isNextRef;
const channel = isRcRef ? 'rc' : 'nightly';
const track = isRcRef ? 'rc' : isNextRef ? 'nightly-next' : 'nightly';
// Nightly ships one universal DMG for downloads plus one thin DMG per
// architecture for updates. Browsers cannot tell Apple silicon from
// Intel, so `cmux-nightly-macos.dmg` and the legacy `appcast.xml`
// feed stay universal; the app's feed resolver moves every install
// onto its architecture's feed at the first update check.
// A manually dispatched fast build is a branch-dogfood artifact only.
// It deliberately produces one Apple silicon DMG and never publishes
// to the shared NIGHTLY release or feed.
// nightly-next ships thin arm64 and x86_64 DMGs. Intel is optional there, so a
// slow or failed Intel leg never holds the arm64 publication. Main NIGHTLY
// remains arm64-only, while RC keeps its universal and thin architecture set.
// RC (`rc/*`) supports triggering split (`arm64` + `x86_64`), all 3 (`arm64`, `x86_64`, `universal`)
// in parallel, or any single variant individually via workflow_dispatch input `variants` (RC_VARIANTS).
// Leo, 2026-12-15: "i guess we'll want to be doing all 3 for the upcoming release tho so just make
// sure it's easy to trigger each!!! either individually or... in parallel...?"
const rawRcVariants = context.eventName === 'workflow_dispatch'
  ? (process.env.RC_VARIANTS || '').trim().toLowerCase()
  : '';
const VALID_RC_VARIANTS = new Set(['', 'auto', 'all', 'split', 'arm64', 'x86_64', 'universal']);
if (!VALID_RC_VARIANTS.has(rawRcVariants)) {
  core.setFailed(`variants must be one of auto, all, split, arm64, x86_64, universal (got '${rawRcVariants}')`);
  return;
}
// A pin is an assertion about the dispatch commit, never a checkout override.
// Only a workflow that supplies this input can request signing without publication.
const rcPrepareSha = process.env.RC_PREPARE_SHA || '';
const rcPrepareOnly = rcPrepareSha !== '';
if (rcPrepareOnly) {
  if (context.eventName !== 'workflow_dispatch' || !isRcVersionRef ||
      !/^[0-9a-f]{40}$/.test(rcPrepareSha) || rcPrepareSha !== context.sha) {
    core.setFailed('RC preparation requires a manual rc/vX.Y.Z dispatch pinned to its full commit SHA.');
    return;
  }
  if (!['arm64', 'x86_64', 'universal', 'all'].includes(rawRcVariants)) {
    core.setFailed('RC preparation requires variants=arm64, x86_64, universal or all.');
    return;
  }
  if (isRcDryRun || fastBuild || buildOnly || seedOnly || process.env.CONTINUE_ONLY === 'true' ||
      process.env.NOTARY_TEST_PASSWORDS === 'true' || process.env.NOTARY_TEST_BROWSER_DATA === 'true' ||
      process.env.NOTARY_PROBE === 'true' || (process.env.NOTARY_IMPORT_PART || 'none') !== 'none') {
    core.setFailed('RC preparation cannot be combined with another build or notary mode.');
    return;
  }
}
core.setOutput('rc_prepare_only', rcPrepareOnly ? 'true' : 'false');
if (isRcDryRun && rawRcVariants === 'arm64') {
  core.setFailed('An RC dry run must compile Intel; variants=arm64 skips x86_64.');
  return;
}
const rcMode = rawRcVariants && rawRcVariants !== 'auto'
  ? rawRcVariants
  : (process.env.RC_INCLUDE_UNIVERSAL === 'true' ? 'all' : 'split');
if (track === 'rc' && rawRcVariants && rawRcVariants !== 'auto') {
  // Explicit single/all variant dispatch on an already-published RC commit builds without needing force=true.
  forceBuild = true;
}
const rcVariantMap = {
  all: ['arm64', 'x86_64', 'universal'],
  split: ['arm64', 'x86_64'],
  arm64: ['arm64'],
  x86_64: ['x86_64'],
  universal: ['universal'],
};
const variants = fastBuild
  ? ['arm64']
  : track === 'nightly-next'
    ? ['arm64', 'x86_64']
    : track === 'rc'
      ? rcVariantMap[rcMode]
      : ['arm64'];
// On live publishing multi-variant RC runs (not rc-dry and not an explicit single-variant dispatch),
// non-arm64 legs are optional so an Intel or universal flake never blocks Apple silicon RC testers.
const optionalVariants = !fastBuild && track === 'nightly-next'
  ? ['x86_64']
  : !fastBuild && track === 'rc' && !isRcDryRun && !rcPrepareOnly && variants.length > 1
    ? variants.filter((v) => v !== 'arm64')
    : [];
// Compile only the slices these variants consume (single-arch arm64 or x86_64 compiles only that arch).
const compileArchs = variants.includes('universal') ? ['arm64', 'x86_64'] : variants;
const feeds = track === 'nightly-next'
  ? ['appcast-arm64.xml', 'appcast-x86_64.xml']
  : track === 'rc' && !fastBuild
    ? variants.map((v) => (v === 'universal' ? 'appcast.xml' : `appcast-${v}.xml`))
    : ['appcast-arm64.xml'];
// variants, optional_variants, compile_archs and feeds are set once oneJob is known (below).
core.setOutput('legacy_variant', 'universal');
const channelIdentity = {
  nightly: {
    bundleId: 'com.cmuxterm.app.nightly',
    appName: 'cmux NIGHTLY',
    urlScheme: 'cmux-nightly',
    dmgPrefix: 'cmux-nightly-macos',
    releaseTag: 'nightly',
    releaseName: 'Nightly',
    feedBase: 'https://files.cmux.com/nightly',
    entitlements: 'cmux.nightly.entitlements',
    iconName: 'AppIcon-Nightly',
  },
  rc: {
    bundleId: 'com.cmuxterm.app.rc',
    appName: 'cmux RC',
    urlScheme: 'cmux-rc',
    dmgPrefix: 'cmux-rc-macos',
    releaseTag: 'rc',
    releaseName: 'Release Candidate',
    feedBase: 'https://files.cmux.com/rc',
    entitlements: 'cmux.rc.entitlements',
    iconName: 'AppIcon-RC',
  },
  // The cmux-next track ships as cmux NIGHTLY, the app the team
  // runs (hq#7156), signed once with the NIGHTLY Developer ID
  // profile and its keychain group (passkeys in the browser).
  'nightly-next': {
    bundleId: 'com.cmuxterm.app.nightly',
    appName: 'cmux NIGHTLY',
    urlScheme: 'cmux-nightly',
    dmgPrefix: 'cmux-nightly-next-macos',
    releaseTag: 'nightly-next',
    releaseName: 'Nightly (cmux-next)',
    feedBase: process.env.NIGHTLY_NEXT_FEED_BASE,
    entitlements: 'cmux.nightly.entitlements',
    iconName: 'AppIcon-Nightly',
  },
}[track];
// The production-identity notary probe (cx-f58x): this build is
// signed and notarized as the stable app. It never gets a feed, a
// Sparkle key, a release or a DMG artifact (see notary_probe below).
const notaryProbe = track === 'nightly-next' && process.env.NOTARY_PROBE === 'true';
// The cmux NIGHTLY-identity probe (a979): the same no-publish run, signed as cmux NIGHTLY.
const nightlyProbe = notaryProbe && process.env.NOTARY_PROBE_IDENTITY === 'nightly';
if (process.env.NOTARY_PROBE_IDENTITY === 'both') {
  core.setFailed('choose one notary probe identity per run (production or nightly)');
}
if (nightlyProbe) {
  Object.assign(channelIdentity, {
    bundleId: 'com.cmuxterm.app.nightly',
    appName: 'cmux NIGHTLY',
    urlScheme: 'cmux-nightly',
    dmgPrefix: 'cmux-next-nightlyprobe-macos',
    releaseName: 'cmux NIGHTLY-identity notary probe',
    feedBase: '',
    entitlements: 'cmux.nightly.entitlements',
    iconName: 'AppIcon-Nightly',
  });
} else if (notaryProbe) {
  Object.assign(channelIdentity, {
    bundleId: 'com.cmuxterm.app',
    appName: 'cmux',
    dmgPrefix: 'cmux-next-prodprobe-macos',
    // releaseTag stays nightly-next: the SSH daemon manifest is
    // named after it. Publication is off (no_publish), so the tag
    // is never written.
    releaseName: 'Production-identity notary probe',
    feedBase: '',
    entitlements: 'cmux.release.entitlements',
    iconName: 'AppIcon',
  });
}
core.setOutput('notary_probe', notaryProbe ? 'true' : 'false');
core.setOutput('sign_channel', nightlyProbe ? 'nightly' : notaryProbe ? 'stable' : track === 'nightly-next' ? 'nightly' : channel);
core.setOutput('profile_channel', nightlyProbe ? 'NIGHTLY' : notaryProbe ? 'RELEASE' : track === 'nightly-next' ? 'NIGHTLY' : channel.toUpperCase());
core.setOutput('channel', channel);
core.setOutput('track', track);
// An RC dry run names no environment: no job of it may hold the signing or publishing secrets.
if (isRcDryRun) core.setOutput('environment', '');
else core.setOutput('environment', isNextRef ? 'release-next' : 'release');
core.setOutput('channel_upper', channel.toUpperCase());
core.setOutput('bundle_id', channelIdentity.bundleId);
core.setOutput('app_name', channelIdentity.appName);
core.setOutput('url_scheme', channelIdentity.urlScheme);
core.setOutput('dmg_prefix', channelIdentity.dmgPrefix);
core.setOutput('release_tag', channelIdentity.releaseTag);
core.setOutput('release_name', channelIdentity.releaseName);
core.setOutput('feed_base', channelIdentity.feedBase);
core.setOutput('entitlements', channelIdentity.entitlements);
core.setOutput('icon_name', channelIdentity.iconName);

// Pin every run to the revision that triggered it. In particular,
// queued main pushes must each build their own merge commit instead
// of all resolving to whichever commit is newest when `decide` runs.
const headSha = context.sha;

// The channel's release tag is the fast completion marker. The
// release body is the publication record: it also tells us that a
// previous run finished uploading this exact commit even when the
// tag move was refused after the assets and feeds were live.
let nightlySha = null;
if (isTrackRef) {
  try {
    const ref = await github.rest.git.getRef({
      owner,
      repo,
      ref: `tags/${channelIdentity.releaseTag}`,
    });
    if (ref.data.object.type === 'commit') {
      nightlySha = ref.data.object.sha;
    } else if (ref.data.object.type === 'tag') {
      const tagObject = await github.rest.git.getTag({
        owner,
        repo,
        tag_sha: ref.data.object.sha,
      });
      nightlySha = tagObject.data.object.sha;
    }
  } catch (error) {
    if (error.status !== 404) throw error;
  }
}

let publishedSha = null;
const canReadReleaseMarker =
  typeof github.rest.repos?.getReleaseByTag === 'function' &&
  typeof exec !== 'undefined' &&
  typeof exec.getExecOutput === 'function';
if (canReadReleaseMarker) {
  try {
    const release = await github.rest.repos.getReleaseByTag({
      owner,
      repo,
      tag: channelIdentity.releaseTag,
    });
    const marker = await exec.getExecOutput(
      'python3',
      ['scripts/ci/nightly-publication-marker.py'],
      { input: Buffer.from(release.data.body || '') },
    );
    publishedSha = marker.stdout.trim() || null;
  } catch (error) {
    if (error.status === 404) {
      // The first publication creates the release.
    } else {
      core.warning(`Could not read the published ${channelIdentity.releaseTag} release marker; building: ${error.message}`);
    }
  }
}

// The nightly-next feed is written before the release tail moves the tag and
// rewrites the release body. Read its source marker here so a tail failure
// cannot leave decide two months behind the build users actually receive.
// A feed read failure keeps the release marker fallback, while a valid feed
// marker always wins because it is the publication itself.
if (isNextRef && channelIdentity.feedBase && feeds.length &&
    typeof exec !== 'undefined' && typeof exec.getExecOutput === 'function') {
  const feedUrl = `${channelIdentity.feedBase.replace(/\/$/, '')}/${feeds[0]}`;
  try {
    const feedSource = await exec.getExecOutput(
      'python3',
      ['scripts/ci/nightly_version.py', 'published-source', '--feed', feedUrl],
      { silent: true },
    );
    const source = feedSource.exitCode === 0 ? feedSource.stdout.trim() : '';
    if (/^[0-9a-f]{40}$/.test(source)) {
      if (publishedSha && publishedSha !== source) {
        core.notice(`The live nightly-next feed serves ${source}; using it instead of the release marker ${publishedSha}`);
      }
      publishedSha = source;
    } else if (feedSource.exitCode !== 0) {
      core.warning(`Could not read the published nightly-next source from ${feedUrl}; using the release marker`);
    }
  } catch (error) {
    core.warning(`Could not read the published nightly-next source from ${feedUrl}; using the release marker: ${error.message}`);
  }
}

// A nightly-next continuation run builds nothing of its own; it
// only publishes an earlier build Apple has since accepted. A
// republish builds and submits nothing either: continue_only skips
// every build job for both (find-nightly-next-recovery skips a republish).
const continueOnly = isNextRef && context.eventName === 'workflow_dispatch' && (process.env.CONTINUE_ONLY === 'true' || republish);
if (process.env.CONTINUE_ONLY === 'true' && !continueOnly) {
  core.setFailed('nightly_next_continue_only runs only on nightly-next');
}
core.setOutput('continue_only', continueOnly ? 'true' : 'false');
const alreadyPublished = !continueOnly && !buildOnly && !forceBuild && (isTrackRef || (isRcRef && !isRcDryRun)) && publishedSha === headSha;
let shouldBuild = !seedOnly && !alreadyPublished && (buildOnly || !isTrackRef || forceBuild || nightlySha !== headSha);
if (resumeOutsideLoop) shouldBuild = false;
// The six-hour schedule only warms caches downstream, and keeps
// its eligibility outputs as they are so that routing still works.
// It is named here because the build-input check below leaves it
// alone, and it explains the final app workload further down.
const scheduledCacheOnly = context.eventName === 'schedule' &&
  context.payload?.schedule === '17 */6 * * *';

// A different commit is not a different app. Web, documentation
// and CI-only merges land between the changes that can alter app
// bytes, and each one otherwise costs a full publishing build, so
// compare the paths changed since the published commit rather than
// the commit itself. Only a proven-neutral change skips: a partial
// comparison, an unknown path, or an API failure builds, force and
// manual dispatch never consult this, and the daily catch-up
// schedule still publishes main HEAD as a backstop.
let unchangedBuildInputs = false;
let buildInputReason = null;
// nightly-next (default off: repo variable NIGHTLY_NEXT_SKIP_HOT_APPLY=1) skips the signed
// rebuild when every change since the published commit is hot-apply only (live_apply.py:
// no-app or web-live). A push to nightly-next also runs cmux-next-web-bundle-publish, which
// signs the `nightly` web update pointer, so the running NIGHTLY takes the web change
// without a new app, and the signer stays free for a build that needs it.
const nextHotApplySkip = isNextRef && process.env.NIGHTLY_NEXT_SKIP_HOT_APPLY === '1';
if (
  shouldBuild &&
  (isMainRef || nextHotApplySkip) &&
  nightlySha &&
  !forceBuild &&
  !buildOnly &&
  // A person asking for this revision by hand gets it, and the
  // 08:47 UTC catch-up still publishes main HEAD every day. That
  // keeps one daily build as a backstop, so a path this check
  // wrongly classifies costs at most a day of staleness.
  context.eventName !== 'workflow_dispatch' &&
  context.eventName !== 'schedule'
) {
  try {
    const { data } = await github.rest.repos.compareCommitsWithBasehead({
      owner,
      repo,
      basehead: `${nightlySha}...${headSha}`,
    });
    // Cumulative since the last published commit, not since the
    // previous push. A three-dot comparison only spans that whole
    // gap when the published commit is the merge base. GitHub
    // caps the file list at 300 entries and paginates commits, so
    // require a list that is under the cap and a commit count that
    // matches the total: a partial answer must not read as proof.
    const files = data.files;
    if (
      data.status === 'ahead' &&
      data.merge_base_commit?.sha === nightlySha &&
      data.total_commits === data.commits?.length &&
      Array.isArray(files) &&
      files.length > 0 &&
      files.length < 300
    ) {
      if (nextHotApplySkip) {
        // A rename is a delete of the old path and an add of the new one.
        const lines = files.flatMap((file) => [
          `${file.status === 'removed' ? 'D' : file.status === 'added' || file.previous_filename ? 'A' : 'M'}\t${file.filename}`,
          ...(file.previous_filename ? [`D\t${file.previous_filename}`] : []),
        ]);
        const verdict = await exec.getExecOutput(
          'python3',
          ['scripts/cmux-next/live_apply.py', '--paths-from', '-'],
          { input: Buffer.from(`${lines.join('\n')}\n`) },
        );
        const decision = JSON.parse(verdict.stdout.trim());
        unchangedBuildInputs = decision.hot_apply_only === true;
        buildInputReason = unchangedBuildInputs
          ? `hot-apply only (${decision.verdict}, ${files.length} files): web ships via the signed nightly web update pointer`
          : `needs a new app (${decision.verdict})`;
      } else {
      const paths = files.flatMap((file) =>
        [file.filename, file.previous_filename].filter(Boolean));
      const classified = await exec.getExecOutput(
        'python3',
        ['scripts/ci/nightly_build_inputs.py', '--files-from', '-'],
        { input: Buffer.from(`${paths.join('\n')}\n`) },
      );
      const decision = JSON.parse(classified.stdout.trim());
      unchangedBuildInputs = decision.build_inputs_changed === false;
      buildInputReason = decision.reason;
      }
    }
  } catch (error) {
    core.warning(`Could not prove the Nightly build inputs unchanged; building: ${error.message}`);
  }
}
if (unchangedBuildInputs) shouldBuild = false;

// Push throttle. Main merges arrive faster than one nightly takes
// to build, sign, and publish (about 45 minutes), so publishing
// every push keeps the macOS pipeline busy around the clock and
// most builds are replaced within the hour. A push to main skips
// while the published commit is younger than the interval. Only
// `push` events on main are throttled: RC branches, manual
// dispatches, and both schedules decide exactly as before, and the
// 08:47 UTC schedule still publishes whatever main HEAD is then.
// Any lookup failure builds.
const minIntervalHours = Number(process.env.PUSH_MIN_INTERVAL_HOURS);
let publishedCommitAgeHours = null;
let pushThrottled = false;
if (
  shouldBuild &&
  context.eventName === 'push' &&
  isMainRef &&
  nightlySha &&
  Number.isFinite(minIntervalHours) &&
  minIntervalHours > 0
) {
  try {
    const published = await github.rest.git.getCommit({
      owner,
      repo,
      commit_sha: nightlySha,
    });
    const committedAt = Date.parse(published.data.committer.date);
    if (Number.isFinite(committedAt)) {
      publishedCommitAgeHours = (Date.now() - committedAt) / 3_600_000;
      pushThrottled = publishedCommitAgeHours < minIntervalHours;
    }
  } catch (error) {
    core.warning(`Could not read the published ${channelIdentity.releaseTag} commit; building: ${error.message}`);
  }
}
let decisionReason;
if (resumeOutsideLoop) {
  decisionReason = `Skipping this resume of run ${process.env.UNSIGNED_RUN}: the nightly-next loop retries its own failed runs at the newest head (retry-nightly-next).`;
} else if (seedOnly) {
  decisionReason = 'Manual cache-only run: refresh compilation caches without building or publishing an app.';
} else if (scheduledCacheOnly) {
  decisionReason = 'Scheduled cache warmup: refresh compilation caches only. The daily 08:47 UTC schedule is the app catch-up run.';
} else if (unchangedBuildInputs) {
  decisionReason =
    `Skipping this build: nothing that reaches the app changed since ${nightlySha.slice(0, 7)} ` +
    `(${buildInputReason}). Use force=true in Run workflow to build this commit anyway.`;
} else if (alreadyPublished) {
  decisionReason =
    `Skipping this build: ${channelIdentity.releaseTag} release metadata already records the exact ` +
    `published commit ${headSha}; a stale tag will be repaired by the next eligible publication. ` +
    'Use force=true in Run workflow to rebuild the same commit.';
} else if (!shouldBuild) {
  decisionReason = 'This main commit is already published. Use force=true in Run workflow to rebuild the same commit; manual runs already bypass the push throttle.';
} else if (pushThrottled) {
  decisionReason =
    `Skipping this push: ${channelIdentity.releaseTag} published ${nightlySha.slice(0, 7)}, ` +
    `committed ${publishedCommitAgeHours.toFixed(2)}h ago (minimum ${minIntervalHours}h). ` +
    'A later eligible push or the 08:47 UTC catch-up can publish an updated main revision. Run workflow bypasses this throttle; force is only needed to rebuild an already published commit.';
} else if (buildOnly) {
  decisionReason = 'Manual build-only measurement: build the unsigned app without publishing.';
} else if (fastBuild) {
  decisionReason = 'Manual fast dogfood build: build an arm64 artifact without publishing the Nightly feed.';
} else if (republish) {
  decisionReason = `Republish run ${process.env.REPUBLISH_RUN} attempt ${process.env.REPUBLISH_ATTEMPT}: build nothing; publish its verified DMG with this run's publication tooling.`;
} else if (rcPrepareOnly) {
  decisionReason = `Prepare RC ${rcMode} at ${headSha} for signing and notarization without publishing.`;
} else if (context.eventName === 'workflow_dispatch') {
  decisionReason = 'Manual dispatch bypasses the push throttle; build the selected revision.';
} else {
  decisionReason = 'The selected revision needs an app build and is not push-throttled.';
}
core.notice(decisionReason);

const shouldPublish = !rcPrepareOnly && !seedOnly && (isTrackRef || (isRcRef && !isRcDryRun)) && !buildOnly && !fastBuild;
if (isRcDryRun) {
  core.notice(`RC dry run (${requestedRef}): builds unsigned RC variants and publishes nothing.`);
}
const appBuildSelected = shouldBuild && !pushThrottled && !scheduledCacheOnly;
// NIGHTLY_NEXT_WRITER governs publication: a nightly-next run that
// publishes builds only while the Mac is the writer. Runs that never
// publish (build-only, fast, notary test and probe dispatches) still build.
const nextWriter = (process.env.NIGHTLY_NEXT_WRITER || 'mac').trim();
const notaryDispatchInput = ['NOTARY_TEST_PASSWORDS', 'NOTARY_TEST_BROWSER_DATA', 'NOTARY_PROBE'].some((name) => process.env[name] === 'true')
  || (process.env.NOTARY_IMPORT_PART || 'none') !== 'none';
const nextNotWriter = track === 'nightly-next' && shouldPublish && !notaryDispatchInput && nextWriter !== 'mac';
if (nextNotWriter) {
  core.warning(`nightly-next writer is '${nextWriter || '<unset>'}' (repository variable NIGHTLY_NEXT_WRITER), not mac: this Mac pipeline builds and publishes nothing. Make the Mac the writer: gh variable set NIGHTLY_NEXT_WRITER -R manaflow-ai/cmux --body mac`);
}
core.setOutput('decision_reason', nextNotWriter ? 'Nightly-next is configured to use a different writer.' : decisionReason);
core.setOutput('should_build', shouldBuild && !pushThrottled && !nextNotWriter ? 'true' : 'false');
core.setOutput('head_sha', headSha);
core.setOutput('force', forceBuild ? 'true' : 'false');
core.setOutput('short_sha', headSha.slice(0, 7));
core.setOutput('published_sha', publishedSha || '');
core.setOutput('should_publish', shouldPublish ? 'true' : 'false');
// cx-f58x notary tests: one nightly-next submission of a diagnostic
// build, never published. Exactly one selector per run.
const importPart = process.env.NOTARY_IMPORT_PART || 'none';
const partFlags = {
  cookies: '-DCMUX_NO_COOKIE_IMPORT',
  'safe-storage': '-DCMUX_NO_SAFE_STORAGE_READ',
  history: '-DCMUX_NO_HISTORY_IMPORT',
  registry: '',
  // Nothing out: the import as it would ship (cx-f58x: does Apple still hold it?).
  full: '',
};
if (importPart !== 'none' && !(importPart in partFlags)) {
  core.setFailed(`unknown notary_test_import_part ${importPart}`);
}
const selectors = [
  process.env.NOTARY_TEST_PASSWORDS === 'true',
  process.env.NOTARY_TEST_BROWSER_DATA === 'true',
  importPart !== 'none',
  process.env.NOTARY_PROBE === 'true',
].filter(Boolean).length;
if (continueOnly && selectors > 0) {
  core.setFailed('nightly_next_continue_only cannot be combined with a notary test input');
}
if (selectors > 1) {
  core.setFailed('choose one notary test input per run (password, browser data, import part, or production probe)');
}
const notaryDispatch = selectors > 0;
const notaryTest = track === 'nightly-next' && notaryDispatch;
if (notaryDispatch && !notaryTest) {
  core.setFailed('the notary test inputs run only on nightly-next');
}
// The browser-import code this build carries.
const shipWithoutImport = track === 'nightly-next' && process.env.NIGHTLY_NEXT_BROWSER_DATA_IMPORT === 'compiled-out';
let importVariant = 'full';
let swiftImportFlags = '';
let emptyBrowserSources = false;
if (notaryTest && importPart !== 'none') {
  importVariant = importPart === 'full' ? 'full' : `no-${importPart}`;
  swiftImportFlags = partFlags[importPart] || '';
  emptyBrowserSources = importPart === 'registry';
} else if (notaryTest && process.env.NOTARY_TEST_PASSWORDS === 'true') {
  importVariant = 'no-passwords';
  swiftImportFlags = '-DCMUX_NO_PASSWORD_IMPORT';
} else if (track === 'nightly-next' && (notaryTest || shipWithoutImport)) {
  // The browser-data notary test, the production probe, and every
  // published nightly-next build while the import is compiled out.
  importVariant = 'no-browser-data';
  swiftImportFlags = '-DCMUX_NO_PASSWORD_IMPORT -DCMUX_NO_BROWSER_DATA_IMPORT';
  emptyBrowserSources = true;
}
const browserDataOut = importVariant === 'no-browser-data';
core.setOutput('import_variant', importVariant);
core.setOutput('swift_import_flags', swiftImportFlags);
core.setOutput('empty_browser_sources', emptyBrowserSources ? 'true' : 'false');
core.setOutput('password_readers_out', browserDataOut || importVariant === 'no-passwords' ? 'true' : 'false');
// NIGHTLY_NEXT_NOTARY_PAUSED=1 stops every nightly-next build that
// carries browser-import code; a compiled-out build may notarize.
const importPaused = track === 'nightly-next' && process.env.NIGHTLY_NEXT_NOTARY_PAUSED === '1' && !notaryTest && !browserDataOut;
// NIGHTLY_NEXT_SUBMISSIONS_PAUSED=1 stops every nightly-next
// submission (a continuation run submits nothing and is exempt).
const submissionsPaused = track === 'nightly-next' && process.env.NIGHTLY_NEXT_SUBMISSIONS_PAUSED === '1' && !continueOnly;
const notaryPaused = importPaused || submissionsPaused;
if (submissionsPaused && appBuildSelected) {
  core.notice('nightly-next notary submissions are paused (repository variable NIGHTLY_NEXT_SUBMISSIONS_PAUSED=1): this run builds and signs, makes no notary submission and publishes nothing.');
}
core.setOutput('notary_paused', notaryPaused ? 'true' : 'false');
core.setOutput('import_paused', importPaused ? 'true' : 'false');
core.setOutput('notary_test', notaryTest ? 'true' : 'false');
// Kept name: the browser-data absence proof runs for this output.
core.setOutput('notary_test_browser_data', browserDataOut ? 'true' : 'false');
core.setOutput('no_publish', rcPrepareOnly || notaryPaused || notaryTest ? 'true' : 'false');
// NIGHTLY_NEXT_ONE_JOB defaults to on: nightly-next-one builds, signs, notarizes and publishes in one job on one Mac.
// Set the repository variable to off to use the split build/sign path (Leo, 2026-11-12).
// A plain manual dispatch of nightly-next takes the one-Mac path too, once the workflow's gates read one_job
// (always, no switch): no source, signed app, DMG or daemon goes between Macs through GitHub (Leo, 2026-12-10).
const oneJobDispatch = context.eventName === 'workflow_dispatch';
const oneJob = isNextRef && (context.eventName === 'push' || Boolean(process.env.LOOP_RETRY) || oneJobDispatch) && track === 'nightly-next' && shouldPublish && !notaryPaused && !notaryTest && !continueOnly && !unsignedResume && !republish && !fastBuild && process.env.NIGHTLY_NEXT_ONE_JOB === 'on';
core.setOutput('one_job', oneJob ? 'true' : 'false');
// nightly-next-one builds one thin arm64 variant on one Mac (one-job.sh paths refuses a list) and publishes the
// feeds it is given: until that job carries an Intel leg, the one-Mac path stays arm64 only, and the Intel build
// ships from the per-variant matrix path (run 48661490056 failed "not [\"arm64\",\"x86_64\"]" there).
const oneJobArm64 = oneJob && variants.includes('x86_64');
if (oneJobArm64) core.notice('nightly-next-one builds arm64 only: the Intel nightly-next ships from the per-variant path.');
core.setOutput('variants', JSON.stringify(oneJobArm64 ? ['arm64'] : variants));
core.setOutput('optional_variants', oneJobArm64 ? '' : optionalVariants.join(' '));
core.setOutput('compile_archs', oneJobArm64 ? 'arm64' : compileArchs.join(' '));
core.setOutput('feeds', oneJobArm64 ? 'appcast-arm64.xml' : feeds.join(' '));
if (notaryTest) {
  core.notice(`cx-f58x notary test (${notaryProbe ? 'production-identity probe, ' : ''}import ${importVariant}): one app notary submission, nothing published.`);
} else if (browserDataOut) {
  core.notice('nightly-next ships with the browser-data import compiled out (NIGHTLY_NEXT_BROWSER_DATA_IMPORT=compiled-out).');
}
if (notaryPaused && appBuildSelected) {
  core.notice('nightly-next notarization is paused (repository variable NIGHTLY_NEXT_NOTARY_PAUSED=1) for a build that includes the browser import: this run builds and signs, stops before the notary submission and publishes nothing.');
}
const nightlyNextSafetyRows = track === 'nightly-next' ? [
  [{data: 'required hold verification', header: true}, 'The signed artifact must pass deterministic checks before notarization and publication.'],
  [{data: 'NIGHTLY_NEXT_NOTARY_PAUSED', header: true}, process.env.NIGHTLY_NEXT_NOTARY_PAUSED === '1'
    ? browserDataOut
      ? 'set, but bypassed for this compiled-out browser-import build; this lane may notarize and publish.'
      : 'ACTIVE — set after Apple status 7000 on 2026-10-07 (a2eec8e6848); builds with browser import stop before submission.'
    : 'inactive'],
] : [];
core.summary
  .addHeading(`${channelIdentity.releaseName} build decision`)
  .addTable([
    [{data: 'requested ref', header: true}, requestedRef],
    [{data: 'channel', header: true}, channel],
    [{data: 'track', header: true}, track],
    [{data: 'build HEAD', header: true}, headSha],
    [{data: 'nightly tag', header: true}, nightlySha ?? '(missing)'],
    [{data: 'release body published commit', header: true}, publishedSha ?? '(missing)'],
    [{data: 'reason', header: true}, decisionReason],
    [{data: 'force build', header: true}, String(forceBuild)],
    [{data: 'push minimum commit age (hours)', header: true}, Number.isFinite(minIntervalHours) && minIntervalHours > 0 ? String(minIntervalHours) : '(disabled)'],
    [{data: 'published commit age (hours)', header: true}, publishedCommitAgeHours === null ? '(not checked)' : publishedCommitAgeHours.toFixed(2)],
    [{data: 'push throttled', header: true}, String(pushThrottled)],
    [{data: 'app build inputs changed', header: true}, buildInputReason === null ? '(not checked)' : String(!unchangedBuildInputs)],
    [{data: 'app build selected', header: true}, String(appBuildSelected)],
    [{data: 'publish app this run', header: true}, String(appBuildSelected && shouldPublish)],
    [{data: 'fast dogfood build', header: true}, String(fastBuild)],
    [{data: 'build-only measurement', header: true}, String(buildOnly)],
    [{data: 'cold compilation cache', header: true}, String(coldCache)],
    [{data: 'variants', header: true}, variants.join(', ')],
    ...nightlyNextSafetyRows,
  ])
  .write();
};
