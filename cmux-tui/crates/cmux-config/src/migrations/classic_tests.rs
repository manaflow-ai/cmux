//! Ports of Swift `ClassicSettingsUpgradeTests` and `ClassicLinkRoutingTests`.

use std::collections::BTreeSet;

use serde_json::{Value, json};

use super::*;

fn classic() -> Value {
    json!({
      "paneBorderColor": "#112233",
      "activePaneBorderColor": "#445566",
      "app": {
        "globalFontMagnification": 120,
        "newWorkspacePlacement": "end",
        "equalizeSplitsOnCreate": true,
        "minimalMode": false,
        "focusHistoryIncludesPanesAndTabs": true
      },
      "notifications": {
        "paneFlashColor": "#778899",
        "paneFlash": false,
        "paneFlashOnTyping": false,
        "unreadPaneRing": true,
        "suppressWhenAppFocused": true
      },
      "diffViewer": { "defaultLayout": "unified" },
      "diff": { "layout": "split" },
      "browser": {
        "showSearchSuggestions": false,
        "defaultSearchEngine": "kagi",
        "discardHiddenWebViews": false
      },
      "sidebar": {
        "showPorts": true,
        "showLog": false,
        "showProgress": false,
        "showPullRequests": true,
        "showBranchDirectory": true,
        "showAgentActivity": false
      }
    })
}

/// Applies the edits to `file`, as the app's one atomic write does.
fn applied(file: &Value, edits: &[PathEdit]) -> Value {
    let mut root = file.clone();
    for (path, value) in edits {
        root = match value {
            Some(value) => crate::value::with_value(&root, value.clone(), path),
            None => without(root, path),
        };
    }
    root
}

fn without(mut root: Value, path: &[String]) -> Value {
    let Some((last, parents)) = path.split_last() else { return root };
    let mut node = &mut root;
    for part in parents {
        match node.get_mut(part) {
            Some(next) => node = next,
            None => return root,
        }
    }
    if let Some(members) = node.as_object_mut() {
        members.remove(last);
    }
    root
}

fn at<'a>(root: &'a Value, path: &str) -> Option<&'a Value> {
    let parts: Vec<&str> = path.split('.').collect();
    value_at(root, &parts)
}

#[test]
fn classic_settings_come_over_on_the_update() {
    let file = classic();
    let root = applied(&file, &rename_edits(&file));
    let expected = [
        ("layout.paneBorderColor", json!("#112233")),
        ("focusRing.color", json!("#445566")),
        ("notifications.attention.color", json!("#778899")),
        ("notifications.attention.flash", json!(false)),
        ("notifications.attention.flashOnTyping", json!(false)),
        ("workspaces.newPlacement", json!("bottom")),
        ("layout.splitSizing", json!("even")),
        ("navigation.history.scope", json!("everything")),
        ("notifications.desktop", json!("whenInactive")),
        ("diff.layout", json!("split")),
        ("browser.omnibar.remoteSuggestions", json!(false)),
        ("browser.searchEngine", json!("kagi")),
        ("browser.hibernation", json!("off")),
        ("sidebar.workspaceRow.ports", json!(true)),
        ("sidebar.workspaceRow.log", json!(false)),
        ("sidebar.workspaceRow.progress", json!(false)),
        ("sidebar.workspaceRow.pullRequest", json!(true)),
        ("sidebar.workspaceRow.directory", json!(true)),
        ("sidebar.workspaceRow.working", json!(false)),
    ];
    for (path, value) in expected {
        assert_eq!(at(&root, path), Some(&value), "{path}");
    }
    // Moved keys are gone; the unread ring is not carried, so it stays.
    assert_eq!(at(&root, "app.newWorkspacePlacement"), None);
    assert_eq!(at(&root, "app.globalFontMagnification"), Some(&json!(120)));
    assert_eq!(at(&root, "diffViewer.defaultLayout"), None);
    assert_eq!(at(&root, "notifications.unreadPaneRing"), Some(&json!(true)));
    assert_eq!(at(&root, "notifications.attention.style"), None);
}

#[test]
fn approximate_classic_values_stay() {
    let file = json!({
      "app": { "globalFontMagnification": 200 },
      "browser": { "defaultSearchEngine": "custom", "customSearchEngineURLTemplate": "https://search.example/?q={query}" },
      "notifications": { "unreadPaneRing": false },
      "sidebar": { "showBranchDirectory": true }
    });
    let root = applied(&file, &rename_edits(&file));
    assert_eq!(at(&root, "app.uiScale"), None);
    assert_eq!(at(&root, "app.globalFontMagnification"), Some(&json!(200)));
    // A custom engine comes over with its template, `{query}` spelled `%s`.
    assert_eq!(at(&root, "browser.searchEngine"), Some(&json!("custom")));
    assert_eq!(
        at(&root, "browser.customSearchEngine.search"),
        Some(&json!("https://search.example/?q=%s"))
    );
    assert_eq!(at(&root, "browser.defaultSearchEngine"), None);
    // The unread ring is left to next's default.
    assert_eq!(at(&root, "notifications.attention.persist"), None);
    assert_eq!(at(&root, "notifications.unreadPaneRing"), Some(&json!(false)));
    assert_eq!(at(&root, "notifications.attention.style"), None);
    assert_eq!(at(&root, "sidebar.workspaceRow.branch"), Some(&json!(true)));
    assert_eq!(at(&root, "sidebar.workspaceRow.directory"), Some(&json!(true)));
}

#[test]
fn a_file_without_classic_keys_needs_no_edit() {
    assert!(rename_edits(&json!({"workspaces": {"newPlacement": "top"}})).is_empty());
    assert!(rename_edits(&json!({})).is_empty());
}

#[test]
fn lines_split_trim_and_drop_comments() {
    assert_eq!(
        lines(&json!("*.corp.example\n\n  intranet.local  ")),
        Some(vec!["*.corp.example".to_owned(), "intranet.local".to_owned()])
    );
    assert_eq!(lines(&json!(["*zoom.us*", "# a comment"])), Some(vec!["*zoom.us*".to_owned()]));
    assert_eq!(lines(&json!(["a", 1])), None);
    assert_eq!(lines(&json!(3)), None);
}

#[test]
fn link_routing_comes_over_from_this_channel_first() {
    let own = json!({
        "browserOpenTerminalLinksInCmuxBrowser": false,
        "browserHostWhitelist": "*.corp.example\n\n  intranet.local  ",
        "browserExternalOpenPatterns": ["*zoom.us*", "# a comment"],
    });
    let stable = json!({ "browserHostWhitelist": "stable.example" });
    let done = BTreeSet::new();
    assert!(preferences_pending(&done));
    let import = preference_edits(&done, &json!({}), &[own.clone(), stable.clone()]);
    assert_eq!(
        import.edits,
        vec![
            (owned(&["browser", "openLinksInCmuxBrowser"]), json!(false)),
            (
                owned(&["browser", "hostsToOpenInEmbeddedBrowser"]),
                json!(["*.corp.example", "intranet.local"])
            ),
            (owned(&["browser", "urlsToAlwaysOpenExternally"]), json!(["*zoom.us*"])),
        ]
    );
    let recorded: BTreeSet<String> = import.done.iter().cloned().collect();
    assert!(!preferences_pending(&recorded));
    // Imported once: a later run writes nothing, even with new values.
    let again = preference_edits(&recorded, &json!({}), &[own, stable]);
    assert!(again.edits.is_empty());
}

#[test]
fn a_disabled_browser_opened_every_link_outside() {
    let stable = json!({
        "browserDisabledOverride": true,
        "browserOpenTerminalLinksInCmuxBrowser": true,
        "browserExternalOpenPatterns": "re:^https://bank\\.example/",
    });
    let import = preference_edits(&BTreeSet::new(), &json!({}), &[json!({}), stable]);
    assert_eq!(
        import.edits,
        vec![
            (owned(&["browser", "openLinksInCmuxBrowser"]), json!(false)),
            (owned(&["browser", "enabled"]), json!(false)),
            (
                owned(&["browser", "urlsToAlwaysOpenExternally"]),
                json!(["re:^https://bank\\.example/"])
            ),
        ]
    );
}

#[test]
fn the_file_and_defaults_win() {
    let source = json!({
        "browserOpenTerminalLinksInCmuxBrowser": true,
        "browserDisabledOverride": false,
        "browserHostWhitelist": "set.example",
    });
    let file = json!({ "browser": { "hostsToOpenInEmbeddedBrowser": ["mine.example"] } });
    let import = preference_edits(&BTreeSet::new(), &file, &[source]);
    // openLinks true and enabled true are next's defaults; the hosts are set.
    assert!(import.edits.is_empty(), "{:?}", import.edits);
    assert!(!preferences_pending(&import.done.iter().cloned().collect()));
    // The older key set in the file counts as imported.
    let file = json!({ "browser": { "openTerminalLinksInCmuxBrowser": true } });
    let import = preference_edits(
        &BTreeSet::new(),
        &file,
        &[json!({"browserOpenTerminalLinksInCmuxBrowser": false})],
    );
    assert!(import.edits.is_empty());
    let done: BTreeSet<String> = ["browser.openTerminalLinksInCmuxBrowser".to_owned()].into();
    assert!(
        preference_edits(
            &done,
            &json!({}),
            &[json!({"browserOpenTerminalLinksInCmuxBrowser": false})]
        )
        .edits
        .is_empty()
    );
}

#[test]
fn defaults_bool_reads_like_user_defaults() {
    assert!(defaults_bool(Some(&json!(true))));
    assert!(defaults_bool(Some(&json!(2))));
    assert!(!defaults_bool(Some(&json!(0))));
    assert!(defaults_bool(Some(&json!("  YES"))));
    assert!(defaults_bool(Some(&json!("007"))));
    assert!(!defaults_bool(Some(&json!("no"))));
    assert!(!defaults_bool(None));
}

#[test]
fn a_custom_engine_without_a_template_stays() {
    let file = json!({ "browser": { "defaultSearchEngine": "custom" } });
    let root = applied(&file, &rename_edits(&file));
    assert_eq!(at(&root, "browser.searchEngine"), None);
    assert_eq!(at(&root, "browser.defaultSearchEngine"), Some(&json!("custom")));
}

#[test]
fn more_classic_file_keys_come_over() {
    let file = json!({
      "app": { "appearance": "dark", "preferredEditor": "code --wait", "warnBeforeQuit": false,
               "systemWideHotkeyEnabled": true },
      "automation": { "claudeBinaryPath": "/opt/claude", "workspaceAutoNaming": false,
                      "agentAutoResume": false },
      "terminal": { "autoResumeAgentSessions": false },
      "integrations": { "claudeCode": { "customClaudePath": "/usr/local/bin/claude" } },
      "sidebar": { "activeTabIndicatorStyle": "solidFill" },
      "markdown": { "fontSize": 18 },
      "fileEditor": { "wordWrap": true, "lineNumbers": false, "currentLineHighlight": false, "tabWidth": 2 }
    });
    let root = applied(&file, &rename_edits(&file));
    let expected = [
        ("appearance.mode", json!("dark")),
        ("app.warnBeforeQuitShortcut", json!(false)),
        ("app.globalHotKey", json!(true)),
        // The first classic key for a next key wins.
        ("agents.providers.claude.path", json!("/usr/local/bin/claude")),
        ("sessions.resumeAgents", json!(false)),
        ("workspaceColors.indicatorStyle", json!("fill")),
        ("markdown.font.size", json!(18)),
        ("editor.wordWrap", json!("on")),
        ("editor.lineNumbers", json!("off")),
        ("editor.renderLineHighlight", json!("none")),
        ("editor.tabSize", json!(2)),
    ];
    for (path, value) in expected {
        assert_eq!(at(&root, path), Some(&value), "{path}");
    }
    for gone in [
        "app.appearance",
        "automation.claudeBinaryPath",
        "fileEditor.wordWrap",
        "markdown.fontSize",
        "terminal.autoResumeAgentSessions",
    ] {
        assert_eq!(at(&root, gone), None, "{gone}");
    }
    // Different in effect, so they stay classic's: an editor command is not an app name,
    // AI naming is not naming from tabs, resume after errors is not resume after a restart.
    assert_eq!(at(&root, "files.textEditor"), None);
    assert_eq!(at(&root, "app.preferredEditor"), Some(&json!("code --wait")));
    assert_eq!(at(&root, "workspaces.autoName"), None);
    assert_eq!(at(&root, "automation.agentAutoResume"), Some(&json!(false)));
}

/// A classic user who changed settings in classic's Settings window: every
/// value lands on the next setting with the same effect, once.
#[test]
fn classic_settings_window_choices_come_over() {
    // One entry each: a single `json!` object this big passes serde_json's macro recursion limit.
    let own: Value = Value::Object(
        [
            ("appIconMode", json!("dark")),
            ("appearanceMode", json!("light")),
            ("newWorkspacePlacement", json!("end")),
            ("workspacePresentationMode", json!("minimal")),
            ("focusHistoryIncludesPanesAndTabs", json!(true)),
            ("equalizeSplitsOnCreate", json!(false)),
            ("preferredEditorCommand", json!("code")),
            // As classic stores it: off and notifications are bools, agentActivity a string.
            ("workspaceAutoReorderOnNotification", json!(false)),
            ("confirmQuit", json!("never")),
            ("warnBeforeQuitShortcut", json!(false)),
            ("warnBeforeClosingTabShortcut", json!(false)),
            ("warnBeforeClosingAgentSession", json!(0)),
            ("systemWideHotkey.enabled", json!(true)),
            ("showMenuBarExtra", json!(false)),
            ("showModifierHoldHints", json!(false)),
            ("claudeCodeCustomClaudePath", json!("/opt/bin/claude")),
            ("workspaceAutoNamingEnabled", json!(false)),
            ("agentAutoResumeEnabled", json!(false)),
            ("terminal.autoResumeAgentSessions", json!(false)),
            ("notificationSound", json!("custom_file")),
            ("notificationSoundCustomFilePath", json!("/Users/me/Sounds/ding.aiff")),
            ("browserSearchEngine", json!("custom")),
            ("browserCustomSearchEngineURLTemplate", json!("https://s.example/?q={query}")),
            ("browserSearchSuggestionsEnabled", json!(false)),
            ("browserHiddenWebViewDiscardEnabled", json!(false)),
            ("notificationDockBadgeEnabled", json!(false)),
            ("notificationPaneRingEnabled", json!(false)),
            ("notificationPaneFlashEnabled", json!(false)),
            ("notificationPaneFlashOnTyping", json!(false)),
            ("notificationPaneFlashColorHex", json!("#FF0000")),
            ("notificationsSuppressWhenAppFocused", json!(true)),
            ("paneBorderColor", json!("#112233")),
            ("activePaneBorderColor", json!("#445566")),
            ("sidebarShowPorts", json!(true)),
            ("sidebarShowPullRequest", json!(true)),
            ("sidebarShowBranchDirectory", json!(true)),
            ("sidebarShowAgentActivity", json!(false)),
            ("sidebarActiveTabIndicatorStyle", json!("rail")),
            ("terminal.beta.predictedEcho.enabled", json!(false)),
            ("markdown.fontSize", json!(20)),
            ("fileEditor.wordWrap", json!(true)),
            ("fileEditor.indentGuides", json!(false)),
            ("fileEditor.tabWidth", json!(2)),
            ("sendAnonymousTelemetry", json!(true)),
        ]
        .into_iter()
        .map(|(key, value): (&str, Value)| (key.to_owned(), value))
        .collect(),
    );
    let import = preference_edits(&BTreeSet::new(), &json!({}), &[own.clone()]);
    let mut root = json!({});
    for (path, value) in &import.edits {
        root = crate::value::with_value(&root, value.clone(), path);
    }
    let expected = [
        ("app.appIcon", json!("dark")),
        ("appearance.mode", json!("light")),
        ("workspaces.newPlacement", json!("bottom")),
        ("navigation.history.scope", json!("everything")),
        ("layout.splitSizing", json!("halve")),
        ("notifications.attention.moveToTop", json!(false)),
        ("app.warnBeforeQuitShortcut", json!(false)),
        ("app.warnBeforeClosingAgentSession", json!(false)),
        ("app.globalHotKey", json!(true)),
        ("app.showMenuBarIcon", json!(false)),
        ("shortcuts.showModifierHoldHints", json!(false)),
        ("agents.providers.claude.path", json!("/opt/bin/claude")),
        ("sessions.resumeAgents", json!(false)),
        ("notifications.sound", json!("/Users/me/Sounds/ding.aiff")),
        ("browser.searchEngine", json!("custom")),
        ("browser.customSearchEngine.search", json!("https://s.example/?q=%s")),
        ("browser.omnibar.remoteSuggestions", json!(false)),
        ("browser.hibernation", json!("off")),
        ("notifications.dockBadge", json!(false)),
        ("notifications.attention.flash", json!(false)),
        ("notifications.attention.flashOnTyping", json!(false)),
        ("notifications.attention.color", json!("#FF0000")),
        ("notifications.desktop", json!("whenInactive")),
        ("layout.paneBorderColor", json!("#112233")),
        ("focusRing.color", json!("#445566")),
        ("workspaceColors.indicatorStyle", json!("leftRail")),
        ("terminal.predictiveLocalEcho", json!(false)),
        ("markdown.font.size", json!(20)),
        ("editor.wordWrap", json!("on")),
        ("editor.guides.indentation", json!(false)),
        ("editor.tabSize", json!(2)),
    ];
    for (path, value) in expected {
        assert_eq!(at(&root, path), Some(&value), "{path}");
    }
    assert_eq!(at(&root, "sidebar.workspaceRow.working"), Some(&json!(false)));
    // Rows stay minimal after the update: a detail Classic had on is not carried, one it had off is.
    for detail in ["ports", "pullRequest", "directory", "branch"] {
        assert_eq!(at(&root, &format!("sidebar.workspaceRow.{detail}")), None, "{detail}");
    }
    // Classic's titlebar preference is intentionally not carried. cmux v2 keeps
    // its own default for every upgrade.
    assert_eq!(at(&root, "window.titlebar"), None);
    // Consent is never carried: telemetry stays off until the person turns it on here.
    assert_eq!(at(&root, "app.sendAnonymousTelemetry"), None);
    // Different in effect: not read.
    assert_eq!(at(&root, "files.textEditor"), None);
    assert_eq!(at(&root, "workspaces.autoName"), None);
    // Left to next's defaults by decision.
    for path in ["app.confirmQuit", "app.warnBeforeClosingTab", "notifications.attention.persist"] {
        assert_eq!(at(&root, path), None, "{path}");
    }
    let unread = [
        "confirmQuit",
        "warnBeforeClosingTabShortcut",
        "notificationPaneRingEnabled",
        "sendAnonymousTelemetry",
        "preferredEditorCommand",
        "workspaceAutoNamingEnabled",
        "agentAutoResumeEnabled",
        "workspacePresentationMode",
    ];
    // Every key the table reads is one the app is told to read.
    let keys = preference_keys();
    for key in own.as_object().into_iter().flat_map(|members| members.keys()) {
        assert!(unread.contains(&key.as_str()) || keys.contains(&key.as_str()), "{key}");
    }
    // Once: the next run writes nothing.
    let recorded: BTreeSet<String> = import.done.iter().cloned().collect();
    assert!(!preferences_pending(&recorded));
    assert!(preference_edits(&recorded, &json!({}), &[own]).edits.is_empty());
}

#[test]
fn values_next_refuses_or_cannot_use_stay() {
    let import = preference_edits(
        &BTreeSet::new(),
        &json!({}),
        &[json!({
            // A custom sound with no file.
            "notificationSound": "custom_file",
            "notificationSoundCustomFilePath": "",
            "appearanceMode": "sepia",
            // A custom engine whose template is not a URL next takes.
            "browserSearchEngine": "custom",
            "browserCustomSearchEngineURLTemplate": "search?q={query}",
            "confirmQuit": "maybe",
        })],
    );
    assert!(import.edits.is_empty(), "{:?}", import.edits);
}

#[test]
fn a_custom_engine_needs_a_template_in_the_end() {
    let source = json!({
        "browserSearchEngine": "custom",
        "browserCustomSearchEngineURLTemplate": "https://s.example/?q={query}",
    });
    // The file's own empty template wins, so the engine would search with Google: it stays unset.
    let file = json!({ "browser": { "customSearchEngine": { "search": "" } } });
    assert!(preference_edits(&BTreeSet::new(), &file, &[source.clone()]).edits.is_empty());
    // The file's own template serves the classic engine.
    let file =
        json!({ "browser": { "customSearchEngine": { "search": "https://mine.example/?q=%s" } } });
    let import = preference_edits(&BTreeSet::new(), &file, &[source]);
    assert_eq!(import.edits, vec![(owned(&["browser", "searchEngine"]), json!("custom"))]);
    // In cmux.json: a template next refuses keeps both classic keys.
    let file = json!({ "browser": { "defaultSearchEngine": "custom",
                                    "customSearchEngineURLTemplate": "search?q={query}" } });
    let root = applied(&file, &rename_edits(&file));
    assert_eq!(at(&root, "browser.searchEngine"), None);
    assert_eq!(at(&root, "browser.defaultSearchEngine"), Some(&json!("custom")));
}

#[test]
fn reorder_reads_classics_bool_and_string() {
    let read = |stored: Value| {
        preference_edits(
            &BTreeSet::new(),
            &json!({}),
            &[json!({ "workspaceAutoReorderOnNotification": stored })],
        )
        .edits
    };
    let off = vec![(owned(&["notifications", "attention", "moveToTop"]), json!(false))];
    assert_eq!(read(json!(false)), off);
    // On is next's default: nothing to write.
    assert!(read(json!(true)).is_empty());
    assert!(read(json!("agentActivity")).is_empty());
}

/// Classic choices that turned an alert, a sound or a link route away from
/// classic's default come over, from the Settings window and from cmux.json;
/// classic's defaults leave next's defaults alone.
#[test]
fn notification_and_link_opener_choices_come_over() {
    let own = json!({
        "notificationSoundWhenFocused": true,
        "notificationAgentPermissionPromptEnabled": false,
        "notificationAgentTurnComplete": "never",
        "browserInterceptTerminalOpenCommandInCmuxBrowser": false,
    });
    let import = preference_edits(&BTreeSet::new(), &json!({}), &[own]);
    let root = applied(
        &json!({}),
        &import
            .edits
            .iter()
            .map(|(path, value)| (path.clone(), Some(value.clone())))
            .collect::<Vec<_>>(),
    );
    let expected = [
        ("notifications.sounds.when", json!("always")),
        ("notifications.delivery.permissionRequest", json!("off")),
        ("notifications.delivery.taskComplete", json!("off")),
        ("terminal.linkOpener.default", json!("system")),
    ];
    for (path, value) in &expected {
        assert_eq!(at(&root, path), Some(value), "{path}");
    }

    let file = json!({
        "notifications": { "soundWhenFocused": true, "agentPermissionPrompt": false,
                           "agentTurnComplete": "never" },
        "browser": { "interceptTerminalOpenCommandInCmuxBrowser": false },
    });
    let root = applied(&file, &rename_edits(&file));
    for (path, value) in &expected {
        assert_eq!(at(&root, path), Some(value), "{path}");
    }

    // Classic's defaults: nothing written, next's defaults apply.
    let defaults = json!({
        "notificationSoundWhenFocused": false,
        "notificationAgentPermissionPromptEnabled": true,
        "notificationAgentTurnComplete": "whenIdle",
        "browserInterceptTerminalOpenCommandInCmuxBrowser": true,
    });
    let import = preference_edits(&BTreeSet::new(), &json!({}), &[defaults]);
    assert!(import.edits.is_empty(), "{:?}", import.edits);
}

/// Off is next's default for these row details, so a Classic off needs no edit, and a file that has one on keeps it.
#[test]
fn a_row_detail_classic_had_off_stays_off() {
    let own = json!({
        "sidebarShowPorts": false,
        "sidebarShowPullRequest": false,
        "sidebarShowBranchDirectory": false,
    });
    let schema = Schema::embedded();
    for detail in ["ports", "pullRequest", "directory", "branch"] {
        let row = schema.row_at(&owned(&["sidebar", "workspaceRow", detail])).unwrap();
        assert_eq!(row.default, Some(json!(false)), "{detail}");
    }
    let file = json!({"sidebar": {"workspaceRow": {"ports": true}}});
    for file in [json!({}), file] {
        assert_eq!(
            preference_edits(&BTreeSet::new(), &file, std::slice::from_ref(&own)).edits,
            vec![]
        );
    }
}

/// A security setting's classic names are security settings too (`Schema::person_row`). The app keeps the
/// same list for its own refusals (`SettingWriter.swift` `classicNames`): change both.
#[test]
fn the_classic_names_of_the_security_settings() {
    let schema = Schema::embedded();
    let named: Vec<(String, String)> = names()
        .filter(|(_, row)| schema.row_at(row).is_some_and(|row| row.needs_person()))
        .map(|(old, row)| (old.join("."), row.join(".")))
        .collect();
    let path = "agents.providers.claude.path".to_string();
    assert_eq!(
        named,
        [
            ("integrations.claudeCode.customClaudePath".to_string(), path.clone()),
            ("automation.claudeBinaryPath".to_string(), path),
            (
                "browser.interceptTerminalOpenCommandInCmuxBrowser".to_string(),
                "terminal.linkOpener.default".to_string()
            ),
        ]
    );
    for (old, row) in named {
        assert_eq!(schema.person_row(&crate::keypath::key_path(&old)).unwrap().key, row);
    }
}
