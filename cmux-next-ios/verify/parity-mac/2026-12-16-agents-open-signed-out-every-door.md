# Agents open signed out on every door (`browser.agents.openSignedOut`: links an agent opens with `open`/`BROWSER`, `cmux open`, new tabs, page calls)

- Section: Browser
- Mac sends: nothing new; the Mac app's control router decides (`BrowserAgentSignedOut`): an agent's `browser.open_link`, `browser.open_split`, `browser.page.new_tab` and `openBrowser` run open in the Agents profile, and its page calls and browser actions on a tab of the person's profile answer `agent_signed_out`
- Phone: an agent the phone starts or messages runs on the Mac, so its links and tabs get the same rule there; the phone shows the resulting tab like any other
- State: not from a phone
- Notes: the setting governs the Mac's cmux browser profiles, which the phone does not have; the phone's own Safari links are the person's, not an agent's
