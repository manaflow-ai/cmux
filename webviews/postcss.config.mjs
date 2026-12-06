// Every webviews build (each vite.config.*, whose roots sit under this directory) loads this file.
// FOCUS-RING: see scripts/postcss/focusRingGate.mjs and src/ui/focusModality.ts.
import focusRingGate from "./scripts/postcss/focusRingGate.mjs";
// HAS-LIST: see scripts/postcss/splitHasLists.mjs (WebKit restyled per key under a minifier `:is(...)`).
import splitHasLists from "./scripts/postcss/splitHasLists.mjs";
// LIST-SUBJECT: see scripts/postcss/keyListSubjects.mjs (a rule with a list for its subject is tried on every element).
import keyListSubjects from "./scripts/postcss/keyListSubjects.mjs";

// Order: the list-subject pass writes selector lists, and the `:has` split then writes one rule for each selector
// of a list that holds a `:has(`, which the minifier would wrap otherwise.
export default { plugins: [focusRingGate(), keyListSubjects(), splitHasLists()] };
