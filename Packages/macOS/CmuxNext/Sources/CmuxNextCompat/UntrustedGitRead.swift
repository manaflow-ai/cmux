public import Foundation

/// How the app runs a `git` that only reads, in a folder whose repository the person never vouched for
/// (a clone, an unpacked archive, a synced folder). Such a repository's own `.git/config`, hooks and
/// attributes name programs, and `status` or `diff` would start them with nobody asking. This is the
/// app's copy of cmux-git's `confine_read` (`cmux-tui/crates/cmux-git/src/run.rs`): no fsmonitor, no
/// hook, no signature check, no external diff or textconv, no filter driver, no run inside a submodule
/// and no fetch.
///
/// Every filter driver is blanked, the person's own ones too: git-lfs reads
/// `lfs.extension.<name>.clean` from the repository's settings and would run it. So a file in Git LFS
/// whose times changed and whose content did not can show as modified.
///
/// Not for what the person asks git to do (stage, commit, push): their hooks and filters belong there.
public nonisolated struct UntrustedGitRead: Sendable {
    /// Before the subcommand. `-c` settings win over every settings file and over ``environment(_:blanking:)``.
    private static let settings = [
        "--no-optional-locks", "--no-pager",
        "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "log.showSignature=false",
        "-c", "diff.submodule=short", "-c", "core.attributesFile=/dev/null", "-c", "diff.orderFile=/dev/null",
        // Plain files that a commit can hold (`HEAD`, `config`, `objects`, `refs`) are no repository.
        "-c", "safe.bareRepository=explicit",
    ]

    /// The arguments that list the settings naming filter drivers and hooks, for ``environment(_:blanking:)``.
    /// git exits 1 when there are none.
    public static func filterListing(in folder: String) -> [String] {
        ["-C", folder] + settings
            + ["config", "--null", "--name-only", "--get-regexp", #"^(filter\..*\.(clean|smudge|process|required)|hook\..*\..*)$"#]
    }

    /// Whether `command` reads the folder's files, so its run needs the filter drivers blanked.
    public static func readsFiles(_ command: [String]) -> Bool {
        command.first == "status" || command.first == "diff"
    }

    /// The arguments for `command` (a subcommand and its own arguments) in `folder`. A submodule
    /// counts as changed only when its commit did: git looks at its files with a `git status`
    /// inside it, under that repository's own settings.
    public static func arguments(_ command: [String], in folder: String) -> [String] {
        var confined = command
        switch command.first {
        case "status": confined.insert("--ignore-submodules=dirty", at: 1)
        case "diff": confined.insert(contentsOf: ["--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty"], at: 1)
        default: break
        }
        return ["-C", folder] + settings + confined
    }

    /// `base` for a confined run, with each filter driver that `listing` (the output of
    /// ``filterListing(in:)``) names blanked, and each hook it names turned off (git 2.54 and later
    /// start `hook.<name>.command`, and `core.hooksPath` does not reach that). nil when a name is not ASCII: `Process` rewrites
    /// accented letters in what it hands over, which would blank some other name and leave this
    /// one, so the read must not run.
    public static func environment(_ base: [String: String], blanking listing: String = "") -> [String: String]? {
        guard listing.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        func names(_ section: String) -> [Substring] {
            Set(listing.split(separator: "\0").compactMap { key -> Substring? in
                guard key.hasPrefix(section), let dot = key.lastIndex(of: "."), dot >= key.index(key.startIndex, offsetBy: section.count)
                else { return nil }
                return key[..<dot].dropFirst(section.count)
            }).sorted()
        }
        // An inherited GIT_DIR, GIT_EXTERNAL_DIFF or GIT_CONFIG_* would undo the settings here.
        var environment = base.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_NO_LAZY_FETCH"] = "1"
        environment["GIT_ALLOW_PROTOCOL"] = ""
        environment["LC_ALL"] = "C"
        // Pairs and not `-c`, which ends the key at the first `=`: a driver may be named `a=b`.
        let blanks = names("filter.").flatMap { driver in
            [("clean", ""), ("smudge", ""), ("process", ""), ("required", "false")].map { ("filter.\(driver).\($0.0)", $0.1) }
        } + names("hook.").map { ("hook.\($0).enabled", "false") }
        environment["GIT_CONFIG_COUNT"] = String(blanks.count)
        for (index, blank) in blanks.enumerated() {
            environment["GIT_CONFIG_KEY_\(index)"] = blank.0
            environment["GIT_CONFIG_VALUE_\(index)"] = blank.1
        }
        return environment
    }
}
