// The iOS .xcstrings catalogs are the translation source of truth for both
// mobile apps. This bridge emits only unambiguous, format-safe entries.
val iosStringsRoot = rootProject.file("../cmux-next-ios/CmuxMobileKit/Sources")
val iosStringsOutput = layout.buildDirectory.dir("generated/ios-strings/res")
val iosStringsReport = layout.buildDirectory.file("generated/ios-strings/report.json")

val generateIosStringResources by tasks.registering(Exec::class) {
    group = "localization"
    description = "Import unambiguous Android strings from the iOS catalogs"
    commandLine(
        "python3",
        rootProject.file("scripts/resources/import_ios_strings.py"),
        "--ios-root", iosStringsRoot,
        "--output", iosStringsOutput.get().asFile,
        "--report", iosStringsReport.get().asFile,
        "--android-root", rootProject.file("app/src/main/java"),
    )
    inputs.file(rootProject.file("scripts/resources/import_ios_strings.py"))
    inputs.files(fileTree(iosStringsRoot) { include("*/Resources/Localizable.xcstrings") })
    inputs.files(fileTree("src/main/java") { include("**/*.kt") })
    outputs.dir(iosStringsOutput)
    outputs.file(iosStringsReport)
}

tasks.named("preBuild") { dependsOn(generateIosStringResources) }
