package dev.cmux.android

import android.content.Context

/** Release builds have no backend override path or stored override state. */
internal object DeveloperBackend {
    val overrideOrigin: String? get() = null
    internal val mobileOrigin: String? get() = null
    const val relayOnly = false
    @Suppress("UNUSED_PARAMETER")
    fun initialize(context: Context) = Unit

    // Keep the test-facing API present for release unit-test compilation. These
    // functions never inspect input or filesystem state in a production APK.
    internal fun allowedOrigin(raw: String): String? = null
    internal fun mobileFor(origin: String): String? = null
    internal fun isTaggedDebugBuild(buildSpace: String = ""): Boolean = false
}
