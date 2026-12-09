"""The popup step of a live tab check: make the pane show the popup's tab before Cmd-W closes "the shown tab".

`app` gives the check's calls: `tabs()` (`browser.page.tabs`, each tab with its `focused` flag), `select(tab)` (the
`tab.focus` action: the tab by id, as a person's click on its strip tab) and `until(predicate, seconds)`.

The step reads which tab shows from the tab list, by id. It never uses a page read with no tab for it: the app lists
a popup a call before its pane selects it, so such a read goes to the opener, then hidden, and parks it for
automation (`agent-host lend`). And it never uses a relative tab key: from the pane's last tab, Cmd-Shift-] wraps to
its first one. On 2026-12-02 (tbfix-v2, cmux-lawrence-2) both did: the read answered "page-a", the key went from
popup B (selected meanwhile) to the pane's agent chat, and Cmd-W closed the chat; B stayed open
(tests/test_tab_popup_shown.py).
"""
from __future__ import annotations


def focused(listed):
    """The id of the tab the app's focus names in a `browser.page.tabs` list, else None."""
    return next((t.get("id") for t in listed if t.get("focused")), None)


def new_tab(before_ids, listed):
    """The id of the tab `listed` has and `before_ids` had not (the popup's), else None."""
    return next((t.get("id") for t in reversed(listed) if t.get("id") not in before_ids), None)


def show_popup(app, popup, seconds=3.0):
    """Waits until the pane shows `popup` (the app selects a Cmd-click's popup itself, a moment after it lists it);
    one opened behind its opener (as Chrome may) is selected by id. True when the pane shows it."""
    shows = lambda: focused(app.tabs()) == popup
    if app.until(shows, seconds):
        return True
    app.select(popup)
    return bool(app.until(shows, seconds))
