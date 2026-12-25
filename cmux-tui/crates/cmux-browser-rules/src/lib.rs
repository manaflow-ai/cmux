//! The browser pane's rules, moved out of the cmux macOS app's Swift (cmuxterm-hq
//! `docs/rfd/drafts/why-swift.md`, row "Browser pane hosting": Swift embeds CEF and WebKit, Rust
//! holds the tab, profile, history, link placement and automation rules).
//!
//! Pure: the app reports the facts and applies the result. It reaches the rules through the app
//! FFI's JSON channel (cmux-layout-reducer-ffi `cmux_layout_reducer_json`, ops in [`ops`]).
//!
//! - [`agent_url`]: the pages an agent-driven tab never loads, shows or scripts
//!   (`AgentURLPolicy`).
//! - [`address`]: rules for a typed address: the IANA top-level domains, the mistyped
//!   top-level domain fix (`HostTypoFixup`) and which failures of an https upgrade load the address
//!   over http (`HTTPSUpgradeFallback`).
//! - [`calculator`]: the omnibox calculator row's arithmetic and its answer text
//!   (`OmniboxCalculator`).
//! - [`download_policy`]: Chrome's automatic downloads rule, per site (`AutomaticDownloadPolicy`).
//! - [`input`]: the browser automation's input rules: a driver key's AppKit key event
//!   (`KeyStroke`, `DOMKeyCodes`) and a driver mouse call's event type (`MouseEventPlan`).
//! - [`load_waits`], [`cookie_backups`], [`cookies`], [`tab_watcher`]: the browser automation's
//!   rules (`LoadWaits`, `CookieBackups`, the cookie calls of `WebKitDriver`, `TabWatcher`), ops in
//!   [`automation_ops`].
//! - [`driver`], [`frames`]: a driver call's params and deadline, where its new tab opens and a
//!   tab's frame tree (`DriverParams`, `CallDeadline`, `AutomationTabPlace`, `FrameTree`), ops in
//!   [`automation_ops`].
//! - [`page_events`]: a driven tab's console and pageerror events, its JavaScript dialogs, and the
//!   cookie backup key's Keychain answers (`PageConsole`, `DialogBroker`, `CookieBackupKeys`), ops
//!   in [`automation_ops`].
//! - [`history`]: the omnibox history ranking (`BrowserHistoryRanker`, `OmniboxQuickScore`,
//!   `OmniboxText`) and the display URL it ranks on (`BrowserURLDisplay.displayText`).
//! - [`links`]: what a link click does (the gesture of a click, the person's
//!   `browser.links.*` mapping), where Chromium's link requests go (`CEFLinkClicks`) and the one
//!   decision for every window Chromium wants to open (`CEFWindowPolicy`).
//! - [`restored_history`]: where a relaunched tab's saved back/forward entries sit around the
//!   engine's own list (`BrowserRestoredHistory`).
//! - [`link_routes`]: which URLs only a Chromium tab shows, the New Tab page, which sign-in tab to
//!   close and a popup's requested size (`ChromiumInternalURL`, `BrowserNewTabPage`, `SignInPageTab`,
//!   `BrowserPopupRequest`).
//! - [`tab_state`]: the tab state machine, the reducer from an engine's navigation events to
//!   the state the chrome renders (`BrowserTabStateMachine`).
//! - [`password_fill`]: when a tab fills saved passwords, and what it sends Chromium's switch
//!   (`PasswordFillPolicy`, `PasswordFillState`).
//! - [`url_filter`]: an organization's URL blocklist and allowlist in Chrome's filter format
//!   (`BrowserURLFilter`, `BrowserURLFilterRule`).

pub mod address;
pub mod agent_url;
pub mod automation_ops;
pub mod calculator;
pub mod cookie_backups;
pub mod cookies;
pub mod download_policy;
pub mod driver;
pub mod frames;
pub mod history;
pub mod input;
pub mod link_routes;
pub mod links;
pub mod load_waits;
pub mod ops;
pub mod page_events;
mod page_still;
pub mod password_fill;
pub mod restored_history;
pub mod tab_state;
pub mod tab_watcher;
pub mod url_filter;

#[cfg(test)]
mod address_tests;
#[cfg(test)]
mod agent_url_tests;
#[cfg(test)]
mod automation_tests;
#[cfg(test)]
mod calculator_tests;
#[cfg(test)]
mod cookie_backups_tests;
#[cfg(test)]
mod cookies_tests;
#[cfg(test)]
mod download_policy_tests;
#[cfg(test)]
mod driver_tests;
#[cfg(test)]
mod frames_tests;
#[cfg(test)]
mod history_tests;
#[cfg(test)]
mod input_tests;
#[cfg(test)]
mod link_routes_tests;
#[cfg(test)]
mod links_tests;
#[cfg(test)]
mod load_waits_tests;
#[cfg(test)]
mod page_events_tests;
#[cfg(test)]
mod page_still_tests;
#[cfg(test)]
mod password_fill_tests;
#[cfg(test)]
mod restored_history_tests;
#[cfg(test)]
mod tab_state_tests;
#[cfg(test)]
mod tab_watcher_tests;
#[cfg(test)]
mod url_filter_tests;
