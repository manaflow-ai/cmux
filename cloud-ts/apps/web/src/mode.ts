// Which of the two web apps this build is. The local one is served by a control plane on this
// computer, or by one with its own accounts. The hosted one (hosted.html, built by
// scripts/build-hosted.ts) shares an origin with its API: that origin signs the person in and
// keeps the session in a cookie no script can read, so the hosted build has no credential.

declare const CLOUD_WEB_HOSTED: true | undefined;

export const HOSTED: boolean = typeof CLOUD_WEB_HOSTED !== "undefined";

/** The words of this build: the hosted app calls a thread a chat, and everything in it is the person's own. */
export const say = (local: string, hosted: string): string => (HOSTED ? hosted : local);
