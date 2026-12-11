import assert from "node:assert/strict";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { ModelPickerFamily, ModelPickerRowIdentity, providerModelItemsForState } from "../src/components/StatusRow";
import type { Provider, SessionOption } from "../src/session";

// Unknown harness IDs draw the ordinary fallback dot, avoiding a browser theme
// dependency in this rendering test. Same-named models must remain distinguishable.
const claude: Provider = { id: "test-claude", label: "Claude", installed: true };
const codex: Provider = { id: "test-codex", label: "Codex", installed: true };
const options: SessionOption[] = [{
  id: "model", kind: "select", label: "Model", value: "shared",
  choices: [{ value: "shared", label: "Shared model", description: "A model" }],
}];
const claudeItem = providerModelItemsForState(claude, claude.id, options, false)[0]!;
const codexItem = providerModelItemsForState(codex, claude.id, options, false)[0]!;
const family = (searching: boolean) => renderToStaticMarkup(createElement(ModelPickerFamily, { provider: claude, searching }));
const row = (item: typeof claudeItem, searching: boolean) => renderToStaticMarkup(createElement(ModelPickerRowIdentity, { item, searching }));

// Search spans all installed harnesses, even though Claude is still selected.
assert.match(family(true), /<span>Models<\/span>/);
assert.doesNotMatch(family(true), /Claude|class="dot"/);
assert.match(row(claudeItem, true), /Claude · A model/);
assert.match(row(codexItem, true), /Codex · A model/);
assert.match(row(codexItem, true), /class="dot"/);
assert.match(row({ ...codexItem, disabled: true, disabledReason: "Upgrade required" }, true), /Codex · Upgrade required/);
assert.match(row({ ...codexItem, description: undefined }, true), />Codex<\/span>/);

// Clearing the search restores the compact single-family presentation.
assert.match(family(false), /<span>Claude<\/span>/);
assert.match(family(false), /class="dot"/);
assert.match(row(claudeItem, false), />A model<\/span>/);
assert.doesNotMatch(row(claudeItem, false), /Claude ·|class="dot"/);
console.log("model picker: global search identifies each harness; family browsing stays compact: OK");
