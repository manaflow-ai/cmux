plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

apply(from = "onboarding-assets.gradle.kts")
apply(from = "shared-strings.gradle.kts")

// Read the same public client configuration used by the other mobile target.
// Never accept server credentials via Gradle arguments or put them in BuildConfig.
val publicConfig = rootProject.file(
    "../Packages/Shared/CmuxAuthRuntime/Sources/CmuxAuthRuntime/Coordinator/AuthConfig.swift"
).readText()
fun publicConstant(key: String): String =
    Regex(Regex.escape(key) + """\s*("[a-zA-Z0-9_.-]+")""").find(publicConfig)?.groupValues?.get(1)
        ?: error("Cannot resolve the shared public auth setting $key")

// A tag changes inlined BuildConfig constants in app and test code. A non-file
// input makes Gradle invalidate incremental Kotlin outputs when the tag changes.
val debugTag = providers.gradleProperty("cmuxTag")
tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
    if (name.startsWith("compileDebug")) {
        inputs.property("cmuxDebugTag", debugTag.orElse(""))
    }
}

val coreDir = rootProject.file(".generated/ffi")
val linkDir = rootProject.file(".generated/link-ffi")
val fcmProjectId = providers.gradleProperty("fcmProjectId").orNull.orEmpty()
val fcmApplicationId = providers.gradleProperty("fcmApplicationId").orNull.orEmpty()
val fcmApiKey = providers.gradleProperty("fcmApiKey").orNull.orEmpty()
val fcmSenderId = providers.gradleProperty("fcmSenderId").orNull.orEmpty()
fun buildConfigString(value: String): String = "\"${value.replace("\\", "\\\\").replace("\"", "\\\"")}\""
val abis = listOf("arm64-v8a", "x86_64")
val nativeInputs = mapOf("cmux_mobile_ffi" to coreDir, "cmux_mobile_link_ffi" to linkDir)
android {
    namespace = "dev.cmux.android"
    compileSdk = 35

    defaultConfig {
        applicationId = "dev.cmux.android"
        manifestPlaceholders["cmuxAppLabel"] = "@string/app_name"
        minSdk = 28
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
        ndk { abiFilters += abis }
        buildConfigField("String", "FCM_PROJECT_ID", buildConfigString(fcmProjectId))
        buildConfigField("String", "FCM_APPLICATION_ID", buildConfigString(fcmApplicationId))
        buildConfigField("String", "FCM_API_KEY", buildConfigString(fcmApiKey))
        buildConfigField("String", "FCM_SENDER_ID", buildConfigString(fcmSenderId))
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    buildTypes {
        debug {
            val tag = debugTag.orNull
            if (tag != null) {
                // Match scripts/lib/mobile-attach.sh and protect the untagged Android build's space.
                require(tag.length <= 64 && tag.matches(Regex("[a-z0-9]+(?:-[a-z0-9]+)*")) &&
                    tag !in setOf("default", "dev", "demo", "prod", "android-parity")) {
                    "Use an unreserved cmuxTag of up to 64 lowercase letters or digits with single inner dashes."
                }
                // Keep the Kotlin class namespace stable. The prefix also allows a numeric tag.
                applicationIdSuffix = ".t${tag.replace('-', '_')}"
                manifestPlaceholders["cmuxAppLabel"] = "cmux $tag"
            }
            buildConfigField("String", "CMUX_BUILD_SPACE", buildConfigString("dev:${tag ?: "android-parity"}"))
            buildConfigField("String", "IDENTITY_PROJECT", publicConstant("developmentProjectId:"))
            buildConfigField("String", "IDENTITY_PUBLIC_KEY", publicConstant("developmentPublishableClientKey:"))
        }
        release {
            buildConfigField("String", "CMUX_BUILD_SPACE", "null")
            buildConfigField("String", "IDENTITY_PROJECT", publicConstant("static let productionProjectId ="))
            buildConfigField("String", "IDENTITY_PUBLIC_KEY", "\"\"")
        }
    }
    buildFeatures {
        compose = true
        buildConfig = true
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    sourceSets["main"].assets.srcDir(layout.buildDirectory.dir("generated/terminal/assets"))
    sourceSets["main"].assets.srcDir(layout.buildDirectory.dir("generated/math/assets"))
    sourceSets["debug"].assets.srcDir(rootProject.file("parity"))
    sourceSets["androidTest"].assets.srcDir(rootProject.file("../schemas/deeplinks"))
    sourceSets["main"].apply {
        res.srcDir(layout.buildDirectory.dir("generated/onboarding/res"))
        res.srcDir(layout.buildDirectory.dir("generated/agent-symbols/res"))
        res.srcDir(layout.buildDirectory.dir("generated/ios-strings/res"))
        nativeInputs.values.forEach { folder ->
            java.srcDir(folder.resolve("kotlin"))
            jniLibs.srcDir(folder.resolve("jni"))
        }
    }
}

val verifySharedRustFfi by tasks.registering {
    group = "verification"
    description = "Validate the UniFFI bindings and both Android architectures before packaging."
    doLast {
        for ((name, folder) in nativeInputs) {
            require(folder.resolve("kotlin").walkTopDown().any { it.extension == "kt" && it.length() > 0 }) {
                "Missing Kotlin bindings for $name. Follow FFI.md."
            }
            for (abi in abis) {
                val lib = folder.resolve("jni/$abi/lib$name.so")
                val elf = lib.takeIf { it.isFile }?.inputStream()?.use { it.readNBytes(20) }
                val machine = if (abi == "arm64-v8a") 183 else 62
                require(elf != null && elf.size == 20 &&
                    elf.take(6) == listOf<Byte>(127, 69, 76, 70, 2, 1) &&
                    elf[18].toInt() and 255 == machine && elf[19].toInt() == 0) {
                    "Missing or wrong architecture for $lib. Follow FFI.md."
                }
            }
        }
    }
}

val syncTerminal by tasks.registering(Sync::class) {
    from(rootProject.file("../web/public/ghostty-vt.wasm"))
    from(rootProject.file("../THIRD_PARTY_LICENSES.md"))
    into(layout.buildDirectory.dir("generated/terminal/assets"))
}

tasks.named("preBuild") { dependsOn(verifySharedRustFfi, syncTerminal) }

dependencies {
    val bom = platform("androidx.compose:compose-bom:2025.06.01")
    implementation(bom)
    implementation("androidx.activity:activity-compose:1.9.3")
    constraints {
        implementation("androidx.fragment:fragment:1.8.9") {
            because("Older transitive fragments can drop permission and activity results")
        }
    }
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
    implementation("com.google.firebase:firebase-messaging:24.1.0")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.ui:ui")
    implementation("com.google.re2j:re2j:1.8")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("io.github.webrtc-sdk:android:125.6422.07")
    implementation("androidx.webkit:webkit:1.12.1")
    implementation("net.java.dev.jna:jna:5.17.0@aar")
    implementation(files(linkDir.resolve("rustls-platform-verifier.aar")))
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
    androidTestImplementation(bom)
    androidTestImplementation("androidx.test.espresso:espresso-core:3.6.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
}
