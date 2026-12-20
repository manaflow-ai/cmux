// Share the iOS first-run tour, font and launch artwork without a second copy.
// Sync owns this directory so removed source files also disappear from the APK.
val iosApp = rootProject.file("../cmux-next-ios")
val kitResources = iosApp.resolve("CmuxMobileKit/Sources/CmuxMobileOnboarding/Resources")
val onboardingResources = tasks.register<Sync>("syncOnboardingResources") {
    into(layout.buildDirectory.dir("generated/onboarding/res"))
    from(iosApp.resolve("App/Assets.xcassets/LaunchMark.imageset/launch-mark@3x.png")) {
        into("drawable-xxhdpi")
        rename { "launch_mark.png" }
    }
    from(kitResources.resolve("Fonts/Geist-SemiBold.ttf")) {
        into("font")
        rename { "onboarding_geist.ttf" }
    }
    from(kitResources.resolve("Fonts/Geist-OFL.txt")) {
        into("raw")
        rename { "onboarding_geist_ofl.txt" }
    }
    // Rendered at 180 px in the shared catalog. Reuse both Home Screen looks
    // for Automatic, and the pinned light rendition for fixed alternatives.
    val previews = iosApp.resolve("CmuxMobileKit/Sources/CmuxMobileSettings/Resources/AppIconPreviews.xcassets")
    listOf("Automatic", "Light", "Dark", "Mono", "Tinted", "TintedDark", "Clear", "ClearDark").forEach { style ->
        val suffix = if (style == "Automatic") "" else "-$style"
        val image = previews.resolve("AppIconPreview-AppIcon$suffix.imageset")
        from(image.resolve("light.png")) {
            into("mipmap-xxhdpi")
            rename { "cmux_icon_${style.lowercase()}.png" }
        }
        if (style == "Automatic") {
            from(image.resolve("dark.png")) {
                into("mipmap-xxhdpi")
                rename { "cmux_icon_automatic_night.png" }
            }
        }
    }
    val catalog = kitResources.resolve("Assets.xcassets")
    from(catalog.resolve("OnboardingPushes.imageset/pushes.png")) {
        into("drawable-nodpi")
        rename { "onboarding_pushes.png" }
    }
    listOf("Terminal", "Agent", "Chief", "Browser").forEach { page ->
        val base = page.lowercase()
        listOf("light", "dark").forEach { theme ->
            from(catalog.resolve("OnboardingTour$page.imageset/$base-$theme.jpg")) {
                into("drawable-nodpi")
                rename { "onboarding_${base}_$theme.jpg" }
            }
        }
    }
}
tasks.named("preBuild") { dependsOn(onboardingResources) }

// Use the same scalable agent artwork in the directory, chat and Feed.
val symbolCatalog = iosApp.resolve("Symbols/Symbols.xcassets")
val symbolDrawables = layout.buildDirectory.dir("generated/agent-symbols/res/drawable")
val importAgentSymbols by tasks.registering(Exec::class) {
    val bridge = rootProject.file("scripts/resources/agent_symbols.py")
    inputs.file(bridge)
    inputs.files(fileTree(symbolCatalog) {
        include("cmux.agent.*.symbolset/*.svg", "cmux.workspaces.*.symbolset/*.svg")
    })
    outputs.dir(symbolDrawables)
    commandLine("python3", bridge, symbolCatalog, symbolDrawables.get().asFile)
}
tasks.named("preBuild") { dependsOn(importAgentSymbols) }

// MathML uses the exact formatter, font and licenses shipped with the Swift app.
val syncMobileMath by tasks.registering(Sync::class) {
    from(iosApp.resolve("CmuxMobileKit/Sources/CmuxMobileMarkdown/Resources/web")) {
        include("temml.min.js", "Temml-Local.css", "Temml.woff2", "THIRD_PARTY.txt")
    }
    into(layout.buildDirectory.dir("generated/math/assets/temml"))
}
tasks.named("preBuild") { dependsOn(syncMobileMath) }
