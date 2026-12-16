package dev.cmux.android

import kotlinx.coroutines.delay

/** Synthetic contents of the same Mac as iOS MockMacFolderHost. No phone files are accessed. */
internal object WorkspaceFolderDemo {
    private const val HOME = "/Users/aziz"
    private const val NOW = 1_796_400_000_000L
    private const val DAY = 86_400_000L
    private val protected = setOf("$HOME/Desktop", "$HOME/Documents", "$HOME/Downloads")

    private fun folder(name: String, days: Long = 1) =
        WorkspaceFolderEntry(name, "folder", modifiedMs = NOW - days * DAY, hidden = name.startsWith('.'))

    private fun file(name: String, bytes: Long, days: Long = 2) =
        WorkspaceFolderEntry(name, "file", bytes, NOW - days * DAY, hidden = name.startsWith('.'))

    private val tree = mapOf(
        "/" to listOf(folder("Applications", 9), folder("Library", 30), folder("System", 60), folder("Users", 3)),
        "/Users" to listOf(folder("aziz", 0), folder("Shared", 40)),
        "/Users/Shared" to emptyList(),
        HOME to listOf(
            folder(".aws", 20), folder(".config", 2), folder(".oh-my-zsh", 30), folder(".ssh", 12),
            folder("Desktop", 0), folder("Developer", 0), folder("Documents"), folder("Downloads", 0),
            folder("Library", 0), folder("Projects", 3), file(".zshrc", 2_140, 5), file("notes.md", 8_712, 1),
        ),
        "$HOME/.oh-my-zsh" to listOf(folder("themes", 30), file("oh-my-zsh.sh", 5_120, 30)),
        "$HOME/.oh-my-zsh/themes" to emptyList(),
        "$HOME/.ssh" to listOf(file("config", 412, 12), file("known_hosts", 2_906, 12)),
        "$HOME/.config" to listOf(folder("git", 2)),
        "$HOME/.config/git" to emptyList(),
        "$HOME/.aws" to listOf(file("config", 96, 20)),
        "$HOME/Library" to listOf(folder("Application Support", 0), folder("Preferences", 0)),
        "$HOME/Library/Application Support" to emptyList(),
        "$HOME/Library/Preferences" to emptyList(),
        "$HOME/Developer" to listOf(folder("cmux", 0), folder("cmux-next-ios", 0), folder("dotfiles", 14), folder("website", 6)),
        "$HOME/Developer/cmux" to listOf(
            folder(".git", 0), folder("Packages", 0), folder("cmux-tui", 0), folder("docs"),
            file("README.md", 6_410, 4), file("Package.swift", 3_022, 0),
        ),
        "$HOME/Developer/cmux/Packages" to listOf(folder("iOS", 0), folder("macOS", 0)),
        "$HOME/Developer/cmux/Packages/iOS" to emptyList(),
        "$HOME/Developer/cmux/Packages/macOS" to emptyList(),
        "$HOME/Developer/cmux/cmux-tui" to listOf(folder("crates", 0), file("Cargo.toml", 4_096, 1)),
        "$HOME/Developer/cmux/cmux-tui/crates" to emptyList(),
        "$HOME/Developer/cmux/docs" to listOf(file("start-here.md", 12_288, 1)),
        "$HOME/Developer/cmux-next-ios" to listOf(folder("CmuxMobileKit", 0), file("README.md", 3_310)),
        "$HOME/Developer/cmux-next-ios/CmuxMobileKit" to emptyList(),
        "$HOME/Developer/dotfiles" to listOf(file("install.sh", 1_812, 14)),
        "$HOME/Developer/website" to listOf(folder("src", 6), file("package.json", 1_640, 6)),
        "$HOME/Developer/website/src" to emptyList(),
        "$HOME/Projects" to listOf(folder("budget-app", 3), folder("photo-sorter", 21)),
        "$HOME/Projects/budget-app" to listOf(file("main.py", 4_410, 3)),
        "$HOME/Projects/photo-sorter" to listOf(file("sort.rs", 9_870, 21)),
        "$HOME/Desktop" to listOf(file("Screenshot 2026-12-03.png", 482_113, 1), folder("talk", 2)),
        "$HOME/Desktop/talk" to emptyList(),
        "$HOME/Documents" to listOf(folder("Taxes", 30), file("plan.pages", 120_300, 4)),
        "$HOME/Documents/Taxes" to emptyList(),
        "$HOME/Downloads" to listOf(file("cmux.dmg", 98_220_120, 0)),
    )

    fun listing(request: String, hidden: Boolean, fullDisk: Boolean = false): WorkspaceFolderListing {
        val path = if (request == "~" || request.startsWith("~/")) HOME + request.drop(1) else request
        if (!fullDisk && protected.any { path == it || path.startsWith("$it/") }) throw WorkspaceFolderError("privacy")
        val rows = tree[path] ?: throw WorkspaceFolderError("not_found")
        return WorkspaceFolderListing(path, HOME, rows.filter { !it.hidden || hidden }.map { row ->
            if (!fullDisk && "$path/${row.name}" in protected) row.copy(locked = true) else row
        })
    }

    suspend fun load(path: String, hidden: Boolean, scene: String): WorkspaceFolderListing {
        delay(if (scene == "workspace-new-folders-loading") 5_000L else 150L)
        if (scene == "workspace-new-folders-off") throw WorkspaceFolderError("off")
        return listing(path, hidden, fullDisk = scene == "workspace-new-folders-full-disk")
    }
}
