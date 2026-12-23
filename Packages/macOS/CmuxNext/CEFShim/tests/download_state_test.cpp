// Checks the shim's download tokens, download URL schemes and pending popups
// (CEFShim/src/download_state.h, no CEF needed;
// scripts/cmux-next/test-shim-downloads-cpp.sh).
#include <cstdio>
#include <map>
#include <set>
#include <string>

#include "../src/download_state.h"
#include "../src/navigation_guard_policy.h"

using cmux_shim::DownloadTable;
using cmux_shim::IsDownloadableUrl;
using cmux_shim::NavigationGuardTable;
using cmux_shim::PendingPopup;
using cmux_shim::PendingPopups;
using cmux_shim::TakeCreatedBy;
using cmux_shim::TakeInsertedCreatedBy;

static int failures = 0;
static int cases = 0;

static void Check(bool ok, const char* what) {
  ++cases;
  if (!ok) {
    ++failures;
    std::fprintf(stderr, "FAIL %s\n", what);
  }
}

// Contexts are profile numbers; callbacks are labels.
static bool SameProfile(const int& a, const int& b) { return a == b; }
using Table = DownloadTable<int, std::string, std::string>;

// P2-1: Chromium counts ids per profile. Profile B's download 1 after
// profile A's download 1 finished is a new download with its own token.
static void TokensAreUniqueAcrossProfiles() {
  Table table(SameProfile);
  const int a = table.Begin(1, 1, "before-a");
  Check(a != 0, "a token is never 0");
  table.Finish(a);
  const int b = table.Begin(2, 1, "before-b");
  Check(b != 0 && b != a, "profile B's id 1 gets its own token");
  Check(table.TokenOf(2, 1) == b, "profile B's updates find B");
  Check(table.TokenOf(1, 1) == 0, "profile A's finished id 1 is ignored");
  // Both profiles running id 1 at once: commands reach the right one.
  const int a2 = table.Begin(1, 7, "before-a2");
  const int b2 = table.Begin(2, 7, "before-b2");
  Check(a2 != b2, "two running id 7s have two tokens");
  Check(!table.Running(a2, "item-a2"), "no held cancel for a2");
  Check(!table.Running(b2, "item-b2"), "no held cancel for b2");
  std::string item;
  Check(table.Command(b2, 0, &item) == Table::Control::kApply && item == "item-b2", "cancel B reaches B");
  Check(table.Command(a2, 1, &item) == Table::Control::kApply && item == "item-a2", "pause A reaches A");
  table.Finish(b2);
  Check(table.TokenOf(2, 7) == 0 && table.TokenOf(1, 7) == a2, "B's DONE does not end A");
  Check(table.Command(b2, 0, &item) == Table::Control::kUnknown, "a finished token takes no command");
}

static void TokensAreNeverReused() {
  Table table(SameProfile);
  int last = 0;
  bool increasing = true;
  for (int i = 0; i < 50; ++i) {
    const int token = table.Begin(1, 1, "b");
    increasing = increasing && token > last;
    last = token;
    table.Finish(token);
  }
  Check(increasing, "tokens only grow");
  Check(table.size() == 0, "finished downloads leave the table");
}

static void ContinueTakesTheCallbackOnce() {
  Table table(SameProfile);
  const int token = table.Begin(3, 9, "before");
  std::string before;
  Check(table.TakeBefore(token, &before) && before == "before", "continue gets the callback");
  Check(!table.TakeBefore(token, &before), "a second continue gets nothing");
  Check(!table.TakeBefore(token + 100, &before), "an unknown token gets nothing");
}

// P3 (3): a cancel before the first update is held and applied then.
static void AnEarlyCancelIsHeld() {
  Table table(SameProfile);
  const int token = table.Begin(1, 4, "before");
  std::string item;
  Check(table.Command(token, 0, &item) == Table::Control::kHeld, "an early cancel is held");
  Check(table.Command(token, 1, &item) == Table::Control::kUnknown, "an early pause is not");
  Check(table.Running(token, "item"), "the first update applies the held cancel");
  Check(!table.Running(token, "item"), "only once");
  Check(table.Command(token, 9, &item) == Table::Control::kUnknown, "unknown commands are refused");
}

// P3 (6): Clear releases every callback before CefShutdown.
static void ClearReleasesEverything() {
  Table table(SameProfile);
  table.Begin(1, 1, "a");
  table.Begin(2, 1, "b");
  table.Clear();
  Check(table.size() == 0 && table.TokenOf(1, 1) == 0, "clear empties the table");
}

// P3 (8): only http, https, data and blob.
static void OnlyWebSchemesDownload() {
  Check(IsDownloadableUrl("https://e.com/a.zip"), "https");
  Check(IsDownloadableUrl("HTTP://e.com/a"), "http, any case");
  Check(IsDownloadableUrl("data:text/plain,x"), "data");
  Check(IsDownloadableUrl("blob:https://e.com/1234"), "blob");
  Check(!IsDownloadableUrl("file:///etc/passwd"), "never file");
  Check(!IsDownloadableUrl("FILE:///etc/passwd"), "never file, any case");
  Check(!IsDownloadableUrl("javascript:alert(1)"), "no javascript");
  Check(!IsDownloadableUrl("chrome://settings"), "no chrome");
  Check(!IsDownloadableUrl("ftp://e.com/a"), "no ftp");
  Check(!IsDownloadableUrl("/etc/passwd"), "no bare path");
  Check(!IsDownloadableUrl(""), "not empty");
  Check(!IsDownloadableUrl(":x"), "no empty scheme");
}

static PendingPopup Popup(int id, const std::string& url, int disposition, bool gesture, int64_t at) {
  PendingPopup popup;
  popup.popup_id = id;
  popup.url = url;
  popup.disposition = disposition;
  popup.user_gesture = gesture;
  popup.at_ms = at;
  return popup;
}

// P3 (2): the popup a new tab belongs to matches by target URL, refused
// popups drop out, and stale ones expire (APopupLivesFiveSeconds).
static void PopupsMatchByURL() {
  PendingPopups popups;
  popups.Remember(5, Popup(1, "https://a.com/", 3, true, 1000));
  popups.Remember(5, Popup(2, "https://b.com/", 4, false, 1010));
  PendingPopup got;
  Check(popups.Take(5, "https://b.com/", 1100, &got) && got.popup_id == 2 && got.disposition == 4 && !got.user_gesture,
        "the tab for b.com gets b.com's disposition and gesture");
  Check(popups.Take(5, "https://a.com/", 1100, &got) && got.popup_id == 1 && got.user_gesture, "then a.com's");
  Check(!popups.Take(5, "", 1100, &got), "nothing left");
}

static void APopupForAnotherURLIsNotTaken() {
  PendingPopups popups;
  popups.Remember(5, Popup(1, "https://a.com/", 3, true, 0));
  PendingPopup got;
  Check(!popups.Take(5, "https://other.com/", 10, &got), "a known other URL takes nothing");
  Check(popups.Take(5, "https://a.com/", 10, &got) && got.popup_id == 1, "the popup stays for its own URL");
}

// Coordinator decision (3): a tab whose URL is unknown at OnAfterCreated
// gets no popup (so no gesture), even when one is live; a known URL takes
// only a popup with that exact URL, never one whose URL is unknown.
static void AnUnknownTabURLTakesNothing() {
  PendingPopups popups;
  popups.Remember(5, Popup(1, "https://a.com/", 3, true, 0));
  popups.Remember(5, Popup(2, "", 3, true, 0));
  PendingPopup got;
  Check(!popups.Take(5, "", 10, &got), "an unknown tab URL takes no popup");
  Check(!popups.Take(5, "https://b.com/", 10, &got), "a known URL never takes a popup with no URL");
  Check(popups.Take(5, "https://a.com/", 10, &got) && got.popup_id == 1 && got.user_gesture,
        "the matching popup is still there");
}

// Coordinator decision (1): the gesture lives 5 s, Chrome's user-activation
// lifetime.
static void APopupLivesFiveSeconds() {
  PendingPopups popups;
  popups.Remember(5, Popup(1, "https://a.com/", 3, true, 0));
  PendingPopup got;
  Check(popups.Take(5, "https://a.com/", 4000, &got) && got.user_gesture, "4 s later: still live");
  popups.Remember(5, Popup(2, "https://a.com/", 3, true, 10000));
  Check(popups.Take(5, "https://a.com/", 15000, &got) && got.popup_id == 2, "exactly 5 s later: still live");
  popups.Remember(5, Popup(3, "https://a.com/", 3, true, 20000));
  Check(!popups.Take(5, "https://a.com/", 25001, &got), "more than 5 s later: gone");
}

static void RefusedPopupsDrop() {
  PendingPopups popups;
  popups.Remember(5, Popup(1, "https://a.com/", 3, true, 0));
  popups.Remember(5, Popup(2, "https://a.com/", 4, false, 0));
  popups.Abort(5, 1);
  PendingPopup got;
  Check(popups.Take(5, "https://a.com/", 10, &got) && got.popup_id == 2, "a refused popup never matches a tab");
}

static void StalePopupsExpire() {
  PendingPopups popups;
  popups.Remember(5, Popup(1, "https://a.com/", 3, true, 0));
  PendingPopup got;
  Check(!popups.Take(5, "https://a.com/", PendingPopups::kLifetimeMs + 1, &got), "older than the lifetime: gone");
  popups.Remember(5, Popup(2, "https://a.com/", 3, true, 50000));
  Check(popups.Take(5, "https://a.com/", 50000 + PendingPopups::kLifetimeMs, &got) && got.popup_id == 2,
        "at the lifetime: still live");
  popups.Remember(5, Popup(3, "https://c.com/", 3, true, 90000));
  popups.Remember(6, Popup(4, "https://c.com/", 3, true, 90000));
  popups.Forget(5);
  Check(!popups.Take(5, "https://c.com/", 90001, &got), "a closed opener's popups are gone");
  Check(popups.Take(6, "https://c.com/", 90001, &got) && got.popup_id == 4, "other openers keep theirs");
}

// User 2026-12-01: "cmd click on links behavior in chrome views is bad, rn it opens new tab and immediately switches
// to it". A Command-click (or middle click) on a link reaches the shim through OpenURLFromTab, not OnBeforePopup, and
// the tab Chromium then makes has no opener: its AFTER_CREATED must still carry the page that asked, the click's
// disposition (NEW_BACKGROUND_TAB, 4) and its gesture, or the App opens it as a selected tab.
static void ALinkOpenGoesWithTheTabItMade() {
  PendingPopups popups;
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://mail.example/2", 4, true, 1000));
  std::string features, url;
  const int64_t packed = TakeCreatedBy(popups, 0, "https://mail.example/2", 1100, &features, &url);
  Check(packed >> 32 == 5, "the tab names the page whose link made it");
  Check((packed & 0xffff) == 4 && ((packed >> 16) & 1) == 1, "with the click's background-tab disposition and gesture");
  Check(url == "https://mail.example/2", "and the link's URL");
  Check(TakeCreatedBy(popups, 0, "https://mail.example/2", 1100, &features, &url) == 0, "taken once");
}

// A link open goes only with a tab of its own URL and no opener of another page; a page's popup never goes with a
// tab that has no opener.
static void ALinkOpenTakesNoOtherTab() {
  PendingPopups popups;
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://mail.example/3", 4, true, 0));
  popups.Remember(6, Popup(9, "https://popup.example/", 3, true, 0));
  std::string features, url;
  Check(TakeCreatedBy(popups, 0, "https://other.example/", 10, &features, &url) == 0, "another URL takes nothing");
  Check(TakeCreatedBy(popups, 0, "", 10, &features, &url) == 0, "an unknown URL takes nothing");
  Check(TakeCreatedBy(popups, 0, "https://popup.example/", 10, &features, &url) == 0,
        "a popup goes only with a tab its own page opened");
  const int64_t own = TakeCreatedBy(popups, 6, "https://popup.example/", 10, &features, &url);
  Check(own >> 32 == 6 && (own & 0xffff) == 3, "the popup's own tab still takes it");
  const int64_t link = TakeCreatedBy(popups, 0, "https://mail.example/3", PendingPopups::kLifetimeMs + 1, &features, &url);
  Check(link == 0, "a link open past its lifetime is gone");
}

// Measured on cmux-lawrence-2 (2026-12-02): a Command-click's tab has no opener and no URL yet at its
// AFTER_CREATED (Chromium starts its navigation after it made the tab). It takes its link open when the fork
// inserts it into a window, by its URL then.
static void ACommandClicksTabTakesItsLinkOpenAtItsInsertion() {
  PendingPopups popups;
  std::map<int, int64_t> unmatched;
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://mail.example/2", 4, true, 1000));
  std::string features, url;
  Check(TakeCreatedBy(popups, 0, "", 1010, &features, &url) == 0, "no URL at its creation: nothing yet");
  unmatched[8] = 0;
  const int64_t packed = TakeInsertedCreatedBy(popups, unmatched, 8, 0, "https://mail.example/2", 1050, &features, &url);
  Check(packed >> 32 == 5 && (packed & 0xffff) == 4 && ((packed >> 16) & 1) == 1,
        "inserted, it names its page, the background-tab disposition and the gesture");
  Check(url == "https://mail.example/2", "with the link's URL");
  Check(unmatched.empty(), "and leaves the noted tabs");
}

// SECURITY: a Shift-click's tab names its page (the App refuses passkeys in a tab a refused page opened) and no
// disposition: its window request says how it opens. With no tab made, its record goes with no later tab of that URL.
static void AShiftClicksTabNamesItsPageOnly() {
  PendingPopups popups;
  std::map<int, int64_t> unmatched;
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://a.example/", 0, true, 1000));
  std::string features, url;
  unmatched[8] = 1000;
  const int64_t packed = TakeInsertedCreatedBy(popups, unmatched, 8, 0, "https://a.example/", 1050, &features, &url);
  Check(packed >> 32 == 5 && (packed & 0xffff) == 0, "the page and no disposition");

  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://a.example/", 4, true, 1000));
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://a.example/", 0, true, 1010));
  popups.ForgetWindowLinkOpen(6, "https://a.example/");
  Check(popups.size() == 2, "another page's request forgets nothing");
  popups.ForgetWindowLinkOpen(5, "https://a.example/");
  popups.ForgetWindowLinkOpen(5, "https://a.example/");
  unmatched[9] = 1020;
  const int64_t command = TakeInsertedCreatedBy(popups, unmatched, 9, 0, "https://a.example/", 1050, &features, &url);
  Check(popups.size() == 0 && (command & 0xffff) == 4, "the Command-click's record stays for its own tab");
}

// Only a tab noted at its creation, once, and only by its own URL.
static void OnlyANotedTabTakesALinkOpenAtItsInsertion() {
  PendingPopups popups;
  std::map<int, int64_t> unmatched;
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://mail.example/3", 4, true, 0));
  std::string features, url;
  Check(TakeInsertedCreatedBy(popups, unmatched, 9, 0, "https://mail.example/3", 10, &features, &url) == 0,
        "a tab not noted at its creation takes nothing");
  unmatched[9] = 0;
  Check(TakeInsertedCreatedBy(popups, unmatched, 9, 0, "https://other.example/", 10, &features, &url) == 0, "another URL takes nothing");
  Check(TakeInsertedCreatedBy(popups, unmatched, 9, 0, "https://mail.example/3", 10, &features, &url) == 0, "only its first insertion counts");
  unmatched[10] = 0;
  Check(TakeInsertedCreatedBy(popups, unmatched, 10, 0, "https://mail.example/3", 10, &features, &url) >> 32 == 5,
        "the link open is still there for its own tab");
}

// Measured on cmux-lawrence-2 (2026-12-02): a Command-click on an element whose handler calls window.open
// (Gmail's rows) makes a tab with its opener but no URL, at its AFTER_CREATED and still at its insertion (the
// opener's renderer starts its load later), so it took no popup and opened selected. At its insertion it takes its
// page's only live popup: the click's disposition, never its gesture (the match is not by URL).
static void ACommandClicksWindowOpenTakesItsPopupAtItsInsertion() {
  PendingPopups popups;
  std::map<int, int64_t> unmatched;
  popups.Remember(5, Popup(3, "https://mail.example/js", 4, true, 1000));
  std::string features, url;
  const int64_t created = TakeCreatedBy(popups, 5, "", 1010, &features, &url);
  Check(created >> 32 == 5 && (created & 0xffff) == 0, "no URL at its creation: its opener, no popup yet");
  unmatched[8] = 0;
  Check(TakeInsertedCreatedBy(popups, unmatched, 8, 6, "", 1050, &features, &url) == 0, "another page's tab never takes it");
  unmatched[8] = 0;
  const int64_t packed = TakeInsertedCreatedBy(popups, unmatched, 8, 5, "", 1050, &features, &url);
  Check(packed >> 32 == 5 && (packed & 0xffff) == 4, "inserted with no URL, its page's tab takes the popup's disposition");
  Check(((packed >> 16) & 1) == 0, "but not its gesture");
  Check(url == "https://mail.example/js", "with the popup's URL");
}

// With two live popups of the page and no URL to tell them apart, the tab takes neither; a URL still picks one.
static void TwoPopupsAndNoURLTakeNothing() {
  PendingPopups popups;
  std::map<int, int64_t> unmatched;
  popups.Remember(5, Popup(3, "https://a.example/", 4, true, 0));
  popups.Remember(5, Popup(4, "https://b.example/", 3, true, 0));
  std::string features, url;
  unmatched[8] = 0;
  Check(TakeInsertedCreatedBy(popups, unmatched, 8, 5, "", 10, &features, &url) == 0, "no URL and two popups: none");
  unmatched[9] = 0;
  const int64_t packed = TakeInsertedCreatedBy(popups, unmatched, 9, 5, "https://b.example/", 10, &features, &url);
  Check(packed >> 32 == 5 && (packed & 0xffff) == 3 && ((packed >> 16) & 1) == 1, "its URL picks its popup, gesture kept");
}

// Review 2026-12-02: a tab noted at its creation but inserted only later (moved to another pane after it was
// placed) takes nothing once a record's lifetime has passed: a stale note never takes another tab's link open.
static void AStaleNoteTakesNothing() {
  PendingPopups popups;
  std::map<int, int64_t> unmatched;
  unmatched[8] = 0;
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://a.example/", 4, true, 9000));
  std::string features, url;
  Check(TakeInsertedCreatedBy(popups, unmatched, 8, 0, "https://a.example/", 9100, &features, &url) == 0,
        "a note older than a record's lifetime takes nothing");
  Check(unmatched.empty(), "and is gone");
  unmatched[9] = 9050;
  Check(TakeInsertedCreatedBy(popups, unmatched, 9, 0, "https://a.example/", 9100, &features, &url) >> 32 == 5,
        "the link open is still there for a fresh tab");
}

// Review 2026-12-02: a link whose handler also calls window.open(this.href). The page's popup tab takes its own
// popup, never the page's link open of the same URL, which stays for the link's tab.
static void APopupTabTakesItsPopupBeforeTheLinkOpen() {
  PendingPopups popups;
  popups.Remember(5, Popup(PendingPopups::kLinkOpen, "https://a.example/", 4, true, 1000));
  popups.Remember(5, Popup(3, "https://a.example/", 3, true, 1001));
  std::string features, url;
  const int64_t popup = TakeCreatedBy(popups, 5, "https://a.example/", 1100, &features, &url);
  Check(popup >> 32 == 5 && (popup & 0xffff) == 3, "the popup tab takes its popup");
  const int64_t link = TakeCreatedBy(popups, 0, "https://a.example/", 1100, &features, &url);
  Check(link >> 32 == 5 && (link & 0xffff) == 4, "the link's tab still takes the link open");
}

static void PeekLinkOpenOpenerFindsWithoutConsuming() {
  PendingPopups popups;
  popups.Remember(7, Popup(1, "https://popup.example/", 3, true, 1000));
  popups.Remember(9, Popup(PendingPopups::kLinkOpen, "http://localhost:3000/", 4, true, 1000));
  Check(popups.PeekLinkOpenOpener("https://popup.example/", 1100) == 0, "ignores non-link popups");
  Check(popups.PeekLinkOpenOpener("http://localhost:3000/", 1100) == 9, "finds link-open opener");
  Check(popups.PeekLinkOpenOpener("http://localhost:3000/", 1100) == 9, "non-destructive");
  std::map<int, int64_t> unmatched{{42, 1050}};
  std::string features, url;
  const int64_t taken = TakeInsertedCreatedBy(popups, unmatched, 42, 0, "http://localhost:3000/", 1100, &features, &url);
  Check(taken >> 32 == 9, "TakeInsertedCreatedBy still consumes the link open");
  Check(popups.PeekLinkOpenOpener("http://localhost:3000/", 1100) == 0, "gone after take");
  popups.Remember(11, Popup(PendingPopups::kLinkOpen, "http://localhost:4000/", 4, true, 1000));
  Check(popups.PeekLinkOpenOpener("http://localhost:4000/", 1000 + PendingPopups::kLifetimeMs + 1) == 0,
        "expired link open is ignored");
}

static void NavigationGuardInheritsSynchronouslyWithoutOverwriting() {
  NavigationGuardTable table;
  table.Set(10, 1 | cmux_shim::kAgentGuardBit);  // loopbackOnly + agent-driven
  table.Set(20, 2);                              // noLoopback
  Check(table.Inherit(11, 10), "child inherits loopbackOnly + agent bits");
  Check(table.StoreMode(11) == 1 && table.IsAgentDriven(11), "inherited mode matches opener");
  Check(table.Inherit(21, 20), "child inherits noLoopback");
  Check(table.StoreMode(21) == 2 && !table.IsAgentDriven(21), "noLoopback inherited without agent bit");
  // Never overwrites an explicit guard already set on the child.
  table.Set(30, 3);
  Check(!table.Inherit(30, 10), "does not overwrite existing child guard");
  Check(table.StoreMode(30) == 3 && !table.IsAgentDriven(30), "child keeps its explicit guard");
  // Unguarded, self, and invalid ids inherit nothing.
  Check(!table.Inherit(40, 99), "unguarded opener inherits nothing");
  Check(!table.Inherit(10, 10), "self inherit refused");
  Check(!table.Inherit(0, 10) && !table.Inherit(12, 0), "non-positive ids refused");
  table.Forget(11);
  Check(table.Mode(11) == 0, "forget clears child guard");
}

int main() {
  TokensAreUniqueAcrossProfiles();
  TokensAreNeverReused();
  ContinueTakesTheCallbackOnce();
  AnEarlyCancelIsHeld();
  ClearReleasesEverything();
  OnlyWebSchemesDownload();
  PopupsMatchByURL();
  APopupForAnotherURLIsNotTaken();
  AnUnknownTabURLTakesNothing();
  APopupLivesFiveSeconds();
  RefusedPopupsDrop();
  StalePopupsExpire();
  ALinkOpenGoesWithTheTabItMade();
  ALinkOpenTakesNoOtherTab();
  ACommandClicksTabTakesItsLinkOpenAtItsInsertion();
  AShiftClicksTabNamesItsPageOnly();
  OnlyANotedTabTakesALinkOpenAtItsInsertion();
  ACommandClicksWindowOpenTakesItsPopupAtItsInsertion();
  TwoPopupsAndNoURLTakeNothing();
  AStaleNoteTakesNothing();
  APopupTabTakesItsPopupBeforeTheLinkOpen();
  PeekLinkOpenOpenerFindsWithoutConsuming();
  NavigationGuardInheritsSynchronouslyWithoutOverwriting();
  std::printf("%d/%d cases passed\n", cases - failures, cases);
  return failures == 0 ? 0 : 1;
}
