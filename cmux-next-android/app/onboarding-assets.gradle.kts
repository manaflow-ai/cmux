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
