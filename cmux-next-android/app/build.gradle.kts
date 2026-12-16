plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}
android {
    namespace = "dev.cmux.android"
    compileSdk = 35
    defaultConfig {
        applicationId = "dev.cmux.android"
        minSdk = 28
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
    }
    buildFeatures { compose = true }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    kotlinOptions { jvmTarget = "17" }
}

// The app consumes the same cmux-mobile-ffi crate that the iOS app links.
// CI generates Kotlin bindings with uniffi and passes their directory and
// cargo-ndk's per-ABI libraries as Gradle properties. Inputs stay optional
// for a fast UI-only debug build, while the verification task makes the
// shared-Rust route explicit for emulator and release builds.
val ffiKotlinDir = providers.gradleProperty("cmuxFfiKotlinDir").orNull
val ffiJniLibsDir = providers.gradleProperty("cmuxFfiJniLibsDir").orNull
if (!ffiKotlinDir.isNullOrBlank()) {
    android.sourceSets["main"].java.srcDir(ffiKotlinDir)
}
if (!ffiJniLibsDir.isNullOrBlank()) {
    android.sourceSets["main"].jniLibs.srcDir(ffiJniLibsDir)
}

tasks.register("verifySharedRustFfi") {
    group = "verification"
    description = "Checks generated uniffi Kotlin bindings and Android .so inputs."
    doLast {
        val kotlinDir = ffiKotlinDir?.let(::file)
        val jniDir = requireNotNull(ffiJniLibsDir?.let(::file)) {
            "Pass -PcmuxFfiJniLibsDir=<cargo-ndk output>"
        }
        require(kotlinDir?.isDirectory == true) {
            "Pass -PcmuxFfiKotlinDir=<uniffi output>; generate it from cmux-mobile-ffi"
        }
        require(jniDir.resolve("arm64-v8a/libcmux_mobile_ffi.so").isFile) {
            "Pass -PcmuxFfiJniLibsDir=<cargo-ndk output> with arm64-v8a/libcmux_mobile_ffi.so"
        }
        require(jniDir.resolve("x86_64/libcmux_mobile_ffi.so").isFile) {
            "The shared Rust FFI must include an x86_64 emulator library"
        }
    }
}

dependencies {
    val bom = platform("androidx.compose:compose-bom:2024.12.01")
    implementation(bom)
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.ui:ui")
    testImplementation("junit:junit:4.13.2")
}
