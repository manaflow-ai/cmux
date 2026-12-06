// A first, local check for secrets in a `cmux feedback` report, run before the
// report is stored or sent anywhere. It catches the common shapes of keys and
// tokens; the feedback tracker runs its own check after this one.

const secretPatterns: readonly RegExp[] = [
  /-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----/,
  /\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}\b/,
  /\bgithub_pat_[A-Za-z0-9_]{40,}\b/,
  // A key has digits; a long kebab-case word (`sk-learn-pipeline-...`) does not match.
  /\bsk-(?:ant-|proj-|live-|test-)?(?=[A-Za-z_-]{0,200}\d)[A-Za-z0-9_-]{24,200}/,
  /\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/,
  /\bxox[abpr]-[A-Za-z0-9-]{10,}\b/,
  /\bcmux_pat_[A-Za-z0-9_-]{16,}\b/,
  // Bounded so a long run of `eyJ-` cannot make the scan quadratic in the body.
  /\beyJ[A-Za-z0-9_-]{8,512}\.eyJ[A-Za-z0-9_-]{8,4096}\.[A-Za-z0-9_-]{8}/,
];

/** Whether any of `texts` looks like it carries a secret. */
export function looksLikeSecret(...texts: readonly string[]): boolean {
  return texts.some((text) => secretPatterns.some((pattern) => pattern.test(text)));
}
