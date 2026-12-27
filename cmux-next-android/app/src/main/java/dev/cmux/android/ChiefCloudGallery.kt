package dev.cmux.android

/**
 * CmuxMobileModel/CloudGate.swift is off for all app builds. Only a requested
 * recovery gallery can display the dormant screens. There is no Cloud account,
 * token, link, or external navigation in this gallery.
 */
internal fun isCloudGallery(debug: Boolean, demo: Boolean, scene: String) =
    debug && demo && listOf("chief-cloud", "chief-machines", "chief-automations", "chief-github")
        .any { scene == it || scene.startsWith("$it-") }

internal enum class GalleryMachineStatus(val label: String) {
    RUNNING("Running"), STARTING("Starting"), PAUSED("Paused")
}

internal data class GalleryMachine(
    val name: String,
    val status: GalleryMachineStatus,
    val memory: Int,
    val idle: Int,
    val cost: String? = null,
    val lastActive: String? = null,
    val keep: Boolean = false,
    val snapshot: String? = null,
) {
    val size get() = "2 vCPU · $memory GB memory · 16 GB disk"
    val powerAction get() = when (status) {
        GalleryMachineStatus.RUNNING -> "Pause"
        GalleryMachineStatus.PAUSED -> "Start"
        GalleryMachineStatus.STARTING -> null
    }
}

// CloudMachinesModel.gallery: 32 GB is locked on the gallery plan.
internal val galleryMemory = listOf(4, 8, 16)
internal val galleryMachines = listOf(
    GalleryMachine("Build box", GalleryMachineStatus.RUNNING, 8, 30, "$0.11 an hour · about $0.17 so far",
        "2 minutes ago", keep = true, snapshot = "Before Xcode 27"),
    GalleryMachine("Repro sandbox", GalleryMachineStatus.STARTING, 4, 0),
    GalleryMachine("Nightly evals", GalleryMachineStatus.PAUSED, 4, 15, "about $1.10 a month while paused", "Yesterday"),
)

internal data class GalleryAutomation(
    val name: String,
    val section: String,
    val schedule: String,
    val task: String,
    val next: String?,
    val history: List<String>,
) {
    val enabled get() = section != "Paused"
    val failed get() = section == "Needs you"
}

internal val galleryAutomations = listOf(
    GalleryAutomation("PR summary", "Needs you", "cron 0 9 * * 1-5 (UTC)",
        "Summarize my open pull requests.", "Tomorrow, 9:00 AM",
        listOf("Today, 9:00 AM · failed · cron · GitHub connection expired", "Yesterday, 9:00 AM · succeeded · cron")),
    GalleryAutomation("Monitor tests", "Today", "every 30m", "Check the test suite for new failures.",
        "Today, 10:30 AM", listOf("Today, 10:00 AM · succeeded · every")),
    GalleryAutomation("Weekly release notes", "Later", "cron 0 10 * * 5 (UTC)",
        "Draft weekly release notes.", "Friday, 10:00 AM", emptyList()),
    GalleryAutomation("Review changes", "Paused", "manual", "Review changes in my workspace.", null, emptyList()),
)

// CloudChatsMemory.keepGalleryChats, shown while the demo channel is opening.
internal val galleryKeptChats = listOf(
    "Fix the flaky login test" to "The retry still races the token refresh",
    "Release notes for 1.4" to "Draft the changelog from the merged PRs",
    "Profile the cold start" to "Where do the first 800 ms go?",
)

internal fun galleryWaitTime(seconds: Int) =
    if (seconds < 5) "Up to 40 s" else "$seconds s · up to 40 s"
